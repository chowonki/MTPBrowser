import AppKit
import Foundation
import FSKit
import ImageIO
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "com.chowonki.MTPBrowser.mtpfs", category: "fs")

@main
struct MTPFSExtension: UnaryFileSystemExtension {
    let fileSystem = MTPFileSystem()
}

/// FSKit module for MTP phones. MTP Browser owns the USB connection and serves the phone over a
/// local WebDAV endpoint; this module turns that endpoint into a real volume:
///
///     mount -F -t mtpfs mtp://127.0.0.1:<port>/<volume> <mount point>
final class MTPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private static func endpoint(_ resource: FSResource) -> (base: URL, name: String)? {
        // Path form (a local volume, listed by Finder): …/MTPBrowser/Devices/<port>/<volume name>
        if let r = resource as? FSPathURLResource {
            let c = r.url.standardizedFileURL.pathComponents
            guard c.count >= 3, c[c.count - 3] == "Devices", let port = Int(c[c.count - 2]),
                  let base = URL(string: "http://127.0.0.1:\(port)/\(DAVClient.encode(c[c.count - 1]))/") else { return nil }
            return (base, c[c.count - 1])
        }
        guard let r = resource as? FSGenericURLResource,
              let host = r.url.host, let port = r.url.port else { return nil }
        let name = r.url.lastPathComponent.removingPercentEncoding ?? r.url.lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        guard let base = URL(string: "http://\(host):\(port)/\(DAVClient.encode(name))/") else { return nil }
        return (base, name)
    }

    func probeResource(resource: FSResource, replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        guard let ep = Self.endpoint(resource) else { return replyHandler(.notRecognized, nil) }
        let id = FSContainerIdentifier(uuid: UUID.stable(for: ep.name))
        replyHandler(.usable(name: Self.mountPointName(ep.name), containerID: id), nil)
    }

    /// fskitd creates /Volumes/<volume name> and refuses non-ASCII names (EINVAL), and Finder drops
    /// a volume from its sidebar once it is renamed, so the volume gets an ASCII name from the start:
    /// the name's ASCII words ("원기의 S26 Ultra" → "S26 Ultra"), else a Latin spelling.
    static func mountPointName(_ name: String) -> String {
        if name.allSatisfy({ $0.isASCII }) { return name }
        func clean(_ s: String) -> String {
            String(s.unicodeScalars.filter { $0.isASCII && $0 != "/" && $0 != ":" }.map(Character.init))
                .split(separator: " ").joined(separator: " ")
        }
        let words = name.split(separator: " ").filter { $0.allSatisfy(\.isASCII) }.joined(separator: " ")
        if words.contains(where: { $0.isLetter || $0.isNumber }) { return clean(words) }
        let latin = (name.applyingTransform(.toLatin, reverse: false) ?? name)
            .applyingTransform(.stripDiacritics, reverse: false) ?? name
        let ascii = clean(latin)
        return ascii.isEmpty ? "MTP Device" : ascii
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping (FSVolume?, (any Error)?) -> Void) {
        guard let ep = Self.endpoint(resource) else {
            return replyHandler(nil, POSIXError(.EINVAL))
        }
        log.info("load \(ep.base.absoluteString, privacy: .public)")
        containerStatus = .ready
        replyHandler(MTPVolume(client: DAVClient(base: ep.base), name: ep.name), nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }
}

extension UUID {
    /// A UUID that is the same every time for the same text (so a phone keeps its volume ID).
    static func stable(for text: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for (i, b) in Array(("mtpfs:" + text).utf8).enumerated() { bytes[i % 16] = bytes[i % 16] &* 31 &+ b }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: - WebDAV client (talks to MTP Browser's local server)

struct DAVEntry {
    var name: String
    var isDirectory: Bool
    var size: UInt64
    var modified: Date
    var created: Date
    var quotaAvailable: UInt64?
    var quotaUsed: UInt64?
}

final class DAVClient: @unchecked Sendable {
    let base: URL
    private let session: URLSession

    init(base: URL) {
        self.base = base
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: cfg)
    }

    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func url(_ path: [String], directory: Bool) -> URL {
        var s = base.absoluteString
        s += path.map(Self.encode).joined(separator: "/")
        if directory && !path.isEmpty { s += "/" }
        return URL(string: s)!
    }

    private func request(_ method: String, _ path: [String], directory: Bool,
                         headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: url(path, directory: directory))
        r.httpMethod = method
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    private static func check(_ response: URLResponse, ok: Set<Int>) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard ok.contains(code) else { throw Self.posix(for: code) }
    }

    static func posix(for status: Int) -> POSIXError {
        switch status {
        case 404, 409: POSIXError(.ENOENT)
        case 403: POSIXError(.EPERM)
        case 405, 412: POSIXError(.EEXIST)
        case 507: POSIXError(.ENOSPC)
        case 0: POSIXError(.ENOTCONN)
        default: POSIXError(.EIO)
        }
    }

    /// Children of a directory (depth 1), or the item itself (depth 0).
    func propfind(_ path: [String], depth: Int, directory: Bool) async throws -> [DAVEntry] {
        var r = request("PROPFIND", path, directory: directory, headers: ["Depth": "\(depth)", "Content-Type": "application/xml"])
        r.httpBody = Data(#"<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind>"#.utf8)
        let (data, resp) = try await session.data(for: r)
        try Self.check(resp, ok: [207])
        let entries = PropfindParser.parse(data)
        guard depth > 0 else { return entries.map(\.entry) }
        // The first response describes the directory itself.
        let selfPath = url(path, directory: true).path
        return entries.filter { !$0.hrefPathMatches(selfPath) }.map(\.entry)
    }

    func read(_ path: [String], offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let r = request("GET", path, directory: false,
                        headers: ["Range": "bytes=\(offset)-\(offset + UInt64(length) - 1)"])
        let (data, resp) = try await session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 416 { return Data() }
        try Self.check(resp, ok: [200, 206])
        return data
    }

    func download(_ path: [String], to file: URL) async throws {
        let (tmp, resp) = try await session.download(for: request("GET", path, directory: false))
        try Self.check(resp, ok: [200])
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: tmp, to: file)
    }

    func put(_ path: [String], from file: URL) async throws {
        let (_, resp) = try await session.upload(for: request("PUT", path, directory: false), fromFile: file)
        try Self.check(resp, ok: [200, 201, 204])
    }

    func putEmpty(_ path: [String]) async throws {
        let (_, resp) = try await session.upload(for: request("PUT", path, directory: false), from: Data())
        try Self.check(resp, ok: [200, 201, 204])
    }

    func mkcol(_ path: [String]) async throws {
        let (_, resp) = try await session.data(for: request("MKCOL", path, directory: true))
        try Self.check(resp, ok: [201])
    }

    func delete(_ path: [String], directory: Bool) async throws {
        let (_, resp) = try await session.data(for: request("DELETE", path, directory: directory))
        try Self.check(resp, ok: [200, 204, 404])
    }

    func move(_ from: [String], to: [String], directory: Bool, overwrite: Bool) async throws {
        let r = request("MOVE", from, directory: directory,
                        headers: ["Destination": url(to, directory: directory).absoluteString,
                                  "Overwrite": overwrite ? "T" : "F"])
        let (_, resp) = try await session.data(for: r)
        try Self.check(resp, ok: [201, 204])
    }
}

/// Minimal PROPFIND (multistatus) parser for the fields the server sends.
final class PropfindParser: NSObject, XMLParserDelegate {
    struct Item {
        var href = ""
        var entry = DAVEntry(name: "", isDirectory: false, size: 0, modified: .distantPast, created: .distantPast)
        func hrefPathMatches(_ path: String) -> Bool {
            let p = (URL(string: href)?.path ?? href).removingPercentEncoding ?? href
            let q = path.removingPercentEncoding ?? path
            return p.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == q.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
    }

    private var items: [Item] = []
    private var cur: Item?
    private var text = ""

    static func parse(_ data: Data) -> [Item] {
        let p = PropfindParser()
        let x = XMLParser(data: data)
        x.shouldProcessNamespaces = true
        x.delegate = p
        x.parse()
        return p.items
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
    private static let iso = ISO8601DateFormatter()

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if name == "response" { cur = Item() }
        if name == "collection" { cur?.entry.isDirectory = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "href": cur?.href = t
        case "displayname": cur?.entry.name = t
        case "getcontentlength": cur?.entry.size = UInt64(t) ?? 0
        case "getlastmodified": if let d = Self.httpDate.date(from: t) { cur?.entry.modified = d }
        case "creationdate": if let d = Self.iso.date(from: t) { cur?.entry.created = d }
        case "quota-available-bytes": cur?.entry.quotaAvailable = UInt64(t)
        case "quota-used-bytes": cur?.entry.quotaUsed = UInt64(t)
        case "response":
            if var c = cur {
                if c.entry.name.isEmpty {
                    let path = (URL(string: c.href)?.path ?? c.href)
                    c.entry.name = (path as NSString).lastPathComponent.removingPercentEncoding ?? ""
                }
                if c.entry.created == .distantPast { c.entry.created = c.entry.modified }
                items.append(c)
            }
            cur = nil
        default: break
        }
        text = ""
    }
}

// MARK: - Items

final class MTPItem: FSItem, @unchecked Sendable {
    let fileID: UInt64
    var path: [String]
    var isDirectory: Bool
    var size: UInt64
    var modified: Date
    var created: Date
    /// Local copy holding unsaved writes (uploaded on close / sync).
    var localFile: URL?
    var dirty = false

    init(fileID: UInt64, path: [String], isDirectory: Bool, size: UInt64 = 0,
         modified: Date = Date(), created: Date = Date()) {
        self.fileID = fileID
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.created = created
        super.init()
    }

    var name: String { path.last ?? "" }
    var key: String { path.joined(separator: "/").lowercased() }
}

// MARK: - Volume

final class MTPVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, FSVolume.OpenCloseOperations,
                       FSVolume.XattrOperations, @unchecked Sendable {
    private let client: DAVClient
    private let lock = NSLock()
    private let root: MTPItem
    private var items: [String: MTPItem] = [:]          // by lowercased path
    private var nextID: UInt64 = 3
    private var listings: [String: (Date, [DAVEntry])] = [:]
    private var quota: (available: UInt64, used: UInt64) = (0, 0)
    private let scratch: URL

    /// Virtual `.VolumeIcon.icns` (a phone) served from memory, so Finder shows a phone icon
    /// without anything being written to the device.
    private var iconItem: MTPItem?
    private var xattrs: [String: [String: Data]] = [:]     // by item key, in memory only
    static let iconName = ".VolumeIcon.icns"
    static let finderInfo = "com.apple.FinderInfo"

    init(client: DAVClient, name: String) {
        self.client = client
        root = MTPItem(fileID: FSItem.Identifier.rootDirectory.rawValue, path: [], isDirectory: true)
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("mtpfs-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        super.init(volumeID: FSVolume.Identifier(uuid: UUID.stable(for: name + "/volume")),
                   volumeName: FSFileName(string: MTPFileSystem.mountPointName(name)))
        items[""] = root
        if let data = Self.phoneIcon() {
            let f = scratch.appendingPathComponent("VolumeIcon.icns")
            if (try? data.write(to: f)) != nil {
                let it = MTPItem(fileID: 2_000_000_000, path: [Self.iconName], isDirectory: false, size: UInt64(data.count))
                it.localFile = f
                iconItem = it
            }
        }
    }

    /// Uses the icon the app serves (a picture the user picked), if there is one.
    private func loadCustomIcon() async {
        let f = scratch.appendingPathComponent("CustomVolumeIcon.icns")
        guard (try? await client.download([".mtpbrowser-volume-icon"], to: f)) != nil,
              let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.uint64Value,
              size > 0 else { return }
        let it = MTPItem(fileID: 2_000_000_000, path: [Self.iconName], isDirectory: false, size: size)
        it.localFile = f
        locked { iconItem = it }
    }

    /// A smartphone glyph rendered as a multi-size .icns.
    private static func phoneIcon() -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.icns.identifier as CFString, 7, nil) else { return nil }
        for px in [16, 32, 64, 128, 256, 512, 1024] {
            let side = CGFloat(px)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            let config = NSImage.SymbolConfiguration(pointSize: side * 0.8, weight: .light)
                .applying(.init(paletteColors: [NSColor(white: 0.32, alpha: 1)]))
            if let sym = NSImage(systemSymbolName: "smartphone", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let sz = sym.size, scale = min(side * 0.86 / sz.width, side * 0.86 / sz.height)
                let w = sz.width * scale, h = sz.height * scale
                sym.draw(in: NSRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
            }
            NSGraphicsContext.restoreGraphicsState()
            guard let cg = rep.cgImage else { return nil }
            CGImageDestinationAddImage(dest, cg, nil)
        }
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: Helpers

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    private func item(for path: [String], entry: DAVEntry) -> MTPItem {
        locked {
            let key = path.joined(separator: "/").lowercased()
            if let it = items[key] {
                if !it.dirty {
                    it.isDirectory = entry.isDirectory
                    it.size = entry.size
                    it.modified = entry.modified
                    it.created = entry.created
                }
                it.path = path
                return it
            }
            let it = MTPItem(fileID: nextID, path: path, isDirectory: entry.isDirectory, size: entry.size,
                             modified: entry.modified, created: entry.created)
            nextID += 1
            items[key] = it
            return it
        }
    }

    private func newItem(path: [String], isDirectory: Bool) -> MTPItem {
        locked {
            let it = MTPItem(fileID: nextID, path: path, isDirectory: isDirectory)
            nextID += 1
            items[it.key] = it
            return it
        }
    }

    private func forget(_ it: MTPItem) {
        locked {
            items[it.key] = nil
            if it.isDirectory {
                let prefix = it.key + "/"
                for k in items.keys where k.hasPrefix(prefix) { items[k] = nil }
            }
        }
    }

    private func invalidate(_ dir: [String]) {
        locked { listings[dir.joined(separator: "/").lowercased()] = nil }
    }

    private func listing(_ dir: [String]) async throws -> [DAVEntry] {
        let key = dir.joined(separator: "/").lowercased()
        if let cached = locked({ listings[key] }), Date().timeIntervalSince(cached.0) < 3 { return cached.1 }
        let entries = try await client.propfind(dir, depth: 1, directory: true)
        locked { listings[key] = (Date(), entries) }
        return entries
    }

    private static func ts(_ d: Date) -> timespec {
        let t = d.timeIntervalSince1970
        return timespec(tv_sec: Int(t), tv_nsec: Int((t - floor(t)) * 1_000_000_000))
    }

    private func attributes(of it: MTPItem) -> FSItem.Attributes {
        let a = FSItem.Attributes()
        a.type = it.isDirectory ? .directory : .file
        a.mode = it.isDirectory ? UInt32(S_IFDIR | 0o755) : UInt32(S_IFREG | 0o644)
        a.linkCount = it.isDirectory ? 2 : 1
        a.uid = getuid()
        a.gid = getgid()
        var size = it.size
        if it.dirty, let f = it.localFile,
           let s = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.uint64Value { size = s }
        a.size = size
        a.allocSize = (size + 4095) / 4096 * 4096
        a.fileID = FSItem.Identifier(rawValue: it.fileID) ?? .invalid
        let parentKey = it.path.dropLast().joined(separator: "/").lowercased()
        let parentID = it.path.isEmpty ? FSItem.Identifier.parentOfRoot.rawValue
            : (locked { items[parentKey]?.fileID } ?? FSItem.Identifier.rootDirectory.rawValue)
        a.parentID = FSItem.Identifier(rawValue: parentID) ?? .invalid
        a.modifyTime = Self.ts(it.modified)
        a.changeTime = Self.ts(it.modified)
        a.accessTime = Self.ts(it.modified)
        a.birthTime = Self.ts(it.created)
        return a
    }

    private func name(_ n: FSFileName) throws -> String {
        guard let s = n.string, !s.isEmpty, s != ".", s != ".." else { throw POSIXError(.EINVAL) }
        return s
    }

    /// Makes sure a file has a local copy to write into (fetching its current content first).
    private func ensureLocal(_ it: MTPItem) async throws -> URL {
        if let f = it.localFile { return f }
        let f = scratch.appendingPathComponent(UUID().uuidString)
        if it.size > 0 {
            try await client.download(it.path, to: f)
        } else {
            FileManager.default.createFile(atPath: f.path, contents: nil)
        }
        it.localFile = f
        return f
    }

    /// Uploads unsaved writes.
    private func flush(_ it: MTPItem) async throws {
        guard it.dirty, let f = it.localFile else { return }
        log.info("upload \(it.path.joined(separator: "/"), privacy: .public)")
        try await client.put(it.path, from: f)
        it.dirty = false
        if let s = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.uint64Value { it.size = s }
        it.modified = Date()
        try? FileManager.default.removeItem(at: f)
        it.localFile = nil
        invalidate(Array(it.path.dropLast()))
    }

    private func run<T>(_ reply: @escaping (T?, (any Error)?) -> Void, _ body: @escaping () async throws -> T) {
        Task {
            do { reply(try await body(), nil) } catch {
                log.error("op failed: \(String(describing: error), privacy: .public)")
                reply(nil, error)
            }
        }
    }

    private func runVoid(_ reply: @escaping ((any Error)?) -> Void, _ body: @escaping () async throws -> Void) {
        Task {
            do { try await body(); reply(nil) } catch {
                log.error("op failed: \(String(describing: error), privacy: .public)")
                reply(error)
            }
        }
    }

    // MARK: Capabilities / statfs / pathconf

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let c = FSVolume.SupportedCapabilities()
        c.supportsPersistentObjectIDs = false
        c.supports64BitObjectIDs = true
        c.supportsHiddenFiles = true
        c.supports2TBFiles = true
        c.supportsFastStatFS = true
        c.doesNotSupportSettingFilePermissions = true
        c.caseFormat = .insensitiveCasePreserving
        return c
    }

    var volumeStatistics: FSStatFSResult {
        let r = FSStatFSResult(fileSystemTypeName: "mtpfs")
        let q = locked { quota }
        let total = q.available + q.used
        r.blockSize = 4096
        r.ioSize = 1 << 20
        r.totalBytes = total
        r.availableBytes = q.available
        r.freeBytes = q.available
        r.usedBytes = q.used
        r.totalBlocks = total / 4096
        r.availableBlocks = q.available / 4096
        r.freeBlocks = q.available / 4096
        r.usedBlocks = q.used / 4096
        return r
    }

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }

    private func refreshQuota() async {
        guard let e = try? await client.propfind([], depth: 0, directory: true).first else { return }
        if let a = e.quotaAvailable, let u = e.quotaUsed { locked { quota = (a, u) } }
    }

    // MARK: Lifecycle

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }

    func unmount(replyHandler: @escaping () -> Void) {
        Task {
            for it in locked({ Array(items.values) }) where it.dirty { try? await flush(it) }
            try? FileManager.default.removeItem(at: scratch)
            replyHandler()
        }
    }

    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) {
        runVoid(replyHandler) {
            for it in self.locked({ Array(self.items.values) }) where it.dirty { try await self.flush(it) }
        }
    }

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, (any Error)?) -> Void) {
        run(replyHandler) {
            _ = try await self.client.propfind([], depth: 0, directory: true)   // fail early if the app is gone
            await self.refreshQuota()
            await self.loadCustomIcon()
            return self.root
        }
    }

    // MARK: Extended attributes (kept in memory; the root advertises the custom icon)

    private func rootFinderInfo() -> Data {
        var d = Data(count: 32)
        d[8] = 0x04                         // kHasCustomIcon (big-endian Finder flags 0x0400)
        return d
    }

    func getXattr(named name: FSFileName, of item: FSItem, replyHandler: @escaping (Data?, (any Error)?) -> Void) {
        guard let it = item as? MTPItem, let n = name.string else { return replyHandler(nil, POSIXError(.EINVAL)) }
        if let v = locked({ xattrs[it.key]?[n] }) { return replyHandler(v, nil) }
        if it.path.isEmpty, n == Self.finderInfo, iconItem != nil { return replyHandler(rootFinderInfo(), nil) }
        replyHandler(nil, POSIXError(.ENOATTR))
    }

    func setXattr(named name: FSFileName, to value: Data?, on item: FSItem, policy: FSVolume.SetXattrPolicy,
                  replyHandler: @escaping ((any Error)?) -> Void) {
        guard let it = item as? MTPItem, let n = name.string else { return replyHandler(POSIXError(.EINVAL)) }
        let err: POSIXError? = locked {
            var attrs = xattrs[it.key] ?? [:]
            let exists = attrs[n] != nil
            switch policy {
            case .mustCreate where exists: return POSIXError(.EEXIST)
            case .mustReplace where !exists, .delete where !exists: return POSIXError(.ENOATTR)
            case .delete: attrs[n] = nil
            default: attrs[n] = value ?? Data()
            }
            xattrs[it.key] = attrs.isEmpty ? nil : attrs
            return nil
        }
        replyHandler(err)
    }

    func listXattrs(of item: FSItem, replyHandler: @escaping ([FSFileName]?, (any Error)?) -> Void) {
        guard let it = item as? MTPItem else { return replyHandler(nil, POSIXError(.EINVAL)) }
        var names = Set(locked { xattrs[it.key].map { Array($0.keys) } ?? [] })
        if it.path.isEmpty, iconItem != nil { names.insert(Self.finderInfo) }
        replyHandler(names.map { FSFileName(string: $0) }, nil)
    }

    func deactivate(options: FSDeactivateOptions = [], replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }

    // MARK: Lookup / attributes

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let dir = directory as? MTPItem, let s = name.string else {
            return replyHandler(nil, nil, POSIXError(.ENOENT))
        }
        if dir.path.isEmpty, s == Self.iconName, let icon = iconItem {
            return replyHandler(icon, FSFileName(string: Self.iconName), nil)
        }
        Task {
            // Items created here but not yet listed by the phone (still being written).
            if let pending = locked({ items[(dir.path + [s]).joined(separator: "/").lowercased()] }), pending.dirty {
                return replyHandler(pending, FSFileName(string: pending.name), nil)
            }
            do {
                let entries = try await listing(dir.path)
                guard let e = entries.first(where: { $0.name.caseInsensitiveCompare(s) == .orderedSame }) else {
                    return replyHandler(nil, nil, POSIXError(.ENOENT))
                }
                let it = item(for: dir.path + [e.name], entry: e)
                replyHandler(it, FSFileName(string: e.name), nil)
            } catch {
                replyHandler(nil, nil, error)
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let it = item as? MTPItem, it !== root else { return replyHandler(nil) }
        runVoid(replyHandler) {
            try await self.flush(it)
            self.locked { if self.items[it.key] === it { self.items[it.key] = nil } }
        }
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let it = item as? MTPItem else { return replyHandler(nil, POSIXError(.ENOENT)) }
        replyHandler(attributes(of: it), nil)
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let it = item as? MTPItem else { return replyHandler(nil, POSIXError(.ENOENT)) }
        run(replyHandler) {
            if newAttributes.isValid(.size), !it.isDirectory {
                let f = try await self.ensureLocal(it)
                let h = try FileHandle(forWritingTo: f)
                try h.truncate(atOffset: newAttributes.size)
                try h.close()
                it.dirty = true
            }
            if newAttributes.isValid(.modifyTime) {
                let t = newAttributes.modifyTime
                it.modified = Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1e9)
            }
            // Permissions, owners and flags can't be stored on the phone: accept and ignore them.
            newAttributes.consumedAttributes = [.size, .modifyTime, .accessTime, .changeTime, .birthTime,
                                                .mode, .uid, .gid, .flags, .backupTime, .addedTime]
            return self.attributes(of: it)
        }
    }

    // MARK: Directory listing

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
                            attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        guard let dir = directory as? MTPItem, dir.isDirectory else { return replyHandler(verifier, POSIXError(.ENOTDIR)) }
        Task {
            do {
                var entries = try await listing(dir.path)
                // Add files being written that the phone doesn't list yet.
                let prefix = dir.key.isEmpty ? "" : dir.key + "/"
                let pending = locked { items.values.filter { $0.dirty && $0.key.hasPrefix(prefix) && $0.path.count == dir.path.count + 1 } }
                for p in pending where !entries.contains(where: { $0.name.caseInsensitiveCompare(p.name) == .orderedSame }) {
                    entries.append(DAVEntry(name: p.name, isDirectory: false, size: p.size, modified: p.modified, created: p.created))
                }
                var index = Int(cookie.rawValue)
                while index < entries.count {
                    let e = entries[index]
                    index += 1
                    let it = item(for: dir.path + [e.name], entry: e)
                    let ok = packer.packEntry(name: FSFileName(string: e.name),
                                              itemType: e.isDirectory ? .directory : .file,
                                              itemID: FSItem.Identifier(rawValue: it.fileID) ?? .invalid,
                                              nextCookie: FSDirectoryCookie(rawValue: UInt64(index)),
                                              attributes: attributes != nil ? self.attributes(of: it) : nil)
                    if !ok { break }
                }
                replyHandler(FSDirectoryVerifier(rawValue: 1), nil)
            } catch {
                replyHandler(verifier, error)
            }
        }
    }

    // MARK: Create / remove / rename

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem,
                    attributes newAttributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let dir = directory as? MTPItem else { return replyHandler(nil, nil, POSIXError(.ENOENT)) }
        Task {
            do {
                let s = try self.name(name)
                let path = dir.path + [s]
                if type == .directory {
                    try await client.mkcol(path)
                } else if type == .file {
                    try await client.putEmpty(path)
                } else {
                    throw POSIXError(.ENOTSUP)
                }
                invalidate(dir.path)
                let it = newItem(path: path, isDirectory: type == .directory)
                newAttributes.consumedAttributes = [.mode, .uid, .gid, .flags, .modifyTime, .accessTime,
                                                    .changeTime, .birthTime, .backupTime, .addedTime, .size]
                replyHandler(it, FSFileName(string: s), nil)
            } catch {
                replyHandler(nil, nil, error)
            }
        }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, nil, POSIXError(.ENOTSUP))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, POSIXError(.ENOTSUP))
    }

    func readSymbolicLink(_ item: FSItem, replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, POSIXError(.EINVAL))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping ((any Error)?) -> Void) {
        guard let it = item as? MTPItem, let dir = directory as? MTPItem else { return replyHandler(POSIXError(.ENOENT)) }
        if it === iconItem { return replyHandler(POSIXError(.EPERM)) }
        runVoid(replyHandler) {
            try await self.client.delete(it.path, directory: it.isDirectory)
            if let f = it.localFile { try? FileManager.default.removeItem(at: f) }
            it.dirty = false
            self.forget(it)
            self.invalidate(dir.path)
        }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        guard let it = item as? MTPItem, let src = sourceDirectory as? MTPItem,
              let dst = destinationDirectory as? MTPItem else { return replyHandler(nil, POSIXError(.ENOENT)) }
        run(replyHandler) {
            let newName = try self.name(destinationName)
            try await self.flush(it)
            let newPath = dst.path + [newName]
            try await self.client.move(it.path, to: newPath, directory: it.isDirectory, overwrite: overItem != nil)
            if let over = overItem as? MTPItem { self.forget(over) }
            self.locked {
                let oldKey = it.key
                self.items[oldKey] = nil
                if it.isDirectory {
                    let prefix = oldKey + "/"
                    for (k, child) in self.items where k.hasPrefix(prefix) {
                        self.items[k] = nil
                        child.path = newPath + Array(child.path.dropFirst(it.path.count))
                        self.items[child.key] = child
                    }
                }
                it.path = newPath
                self.items[it.key] = it
            }
            self.invalidate(src.path)
            self.invalidate(dst.path)
            return FSFileName(string: newName)
        }
    }

    // MARK: Open / close

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler: @escaping ((any Error)?) -> Void) {
        guard let it = item as? MTPItem else { return replyHandler(nil) }
        // `modes` are the modes still open; upload once nothing keeps the file open for writing.
        if modes.contains(.write) { return replyHandler(nil) }
        runVoid(replyHandler) { try await self.flush(it) }
    }

    // MARK: Data

    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, (any Error)?) -> Void) {
        guard let it = item as? MTPItem, !it.isDirectory else { return replyHandler(0, POSIXError(.EISDIR)) }
        let want = min(length, buffer.length)
        Task {
            do {
                let data: Data
                if let f = it.localFile {
                    let h = try FileHandle(forReadingFrom: f)
                    try h.seek(toOffset: UInt64(offset))
                    data = try h.read(upToCount: want) ?? Data()
                    try h.close()
                } else {
                    data = try await client.read(it.path, offset: UInt64(offset), length: want)
                }
                let n = min(data.count, want)
                buffer.withUnsafeMutableBytes { dst in
                    data.withUnsafeBytes { src in
                        if n > 0 { dst.baseAddress!.copyMemory(from: src.baseAddress!, byteCount: n) }
                    }
                }
                replyHandler(n, nil)
            } catch {
                replyHandler(0, error)
            }
        }
    }

    func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler: @escaping (Int, (any Error)?) -> Void) {
        guard let it = item as? MTPItem, !it.isDirectory else { return replyHandler(0, POSIXError(.EISDIR)) }
        if it === iconItem { return replyHandler(0, POSIXError(.EPERM)) }
        Task {
            do {
                let f = try await ensureLocal(it)
                let h = try FileHandle(forWritingTo: f)
                try h.seek(toOffset: UInt64(offset))
                try h.write(contentsOf: contents)
                try h.close()
                it.dirty = true
                replyHandler(contents.count, nil)
            } catch {
                replyHandler(0, error)
            }
        }
    }
}
