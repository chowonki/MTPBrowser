import Foundation
import UniformTypeIdentifiers
import MTPKit

/// WebDAV front-end for one MTP device, so Finder can mount the phone as a drive.
/// URL layout: http://127.0.0.1:<port>/<volume>/<path…>
/// With a single storage the volume root is that storage; otherwise each storage is a top folder.
actor DAVServer {
    let device: MTPDevice
    let volumeName: String
    private var storages: [MTPStorage]
    private var http: HTTPServer?
    private(set) var port: UInt16 = 0

    // Folder listing cache
    private struct Key: Hashable { var storage: UInt32; var parent: UInt32 }
    private var listings: [Key: (Date, [MTPObject])] = [:]
    // Downloaded file cache: "handle-size" → local file
    private var fileCache: [String: URL] = [:]
    private var inflight: [String: Task<URL, Error>] = [:]
    // Finder metadata (._* AppleDouble, .DS_Store) kept in memory instead of littering the phone.
    private var virtualFiles: [String: (Data, Date)] = [:]
    private let cacheDir: URL

    init(device: MTPDevice, volumeName: String, storages: [MTPStorage]) {
        self.device = device
        self.volumeName = volumeName
        self.storages = storages
        cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("MTPBrowser-dav-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    func start() async throws -> UInt16 {
        let server = try HTTPServer { [weak self] req in
            guard let self else { return .status(503) }
            return await self.handle(req)
        }
        http = server
        port = try await server.start()
        return port
    }

    func stop() {
        http?.stop()
        http = nil
        try? FileManager.default.removeItem(at: cacheDir)
    }

    func update(storages: [MTPStorage]) { self.storages = storages }

    /// Asks the phone for its current free space (kept as it was if the phone doesn't answer).
    private func refreshSpace() async {
        for s in storages {
            guard let now = try? await device.storageInfo(s.id) else { continue }
            if let i = storages.firstIndex(where: { $0.id == s.id }) { storages[i] = now }
        }
    }

    /// Folders and spool files left by a run that was killed; they can be as large as the files copied.
    static func removeLeftovers() {
        let fm = FileManager.default
        for u in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        where u.lastPathComponent.hasPrefix("MTPBrowser-put-") || u.lastPathComponent.hasPrefix("MTPBrowser-dav-") {
            try? fm.removeItem(at: u)
        }
    }

    /// Drop cached listings (call after the app itself changed something on the device).
    func invalidateAll() { listings.removeAll() }

    var mountURL: URL {
        URL(string: "http://127.0.0.1:\(port)/\(Self.encode(volumeName))/")!
    }

    // MARK: - Paths

    private enum Node {
        case root                       // multi-storage top level
        case storage(MTPStorage)
        case object(MTPObject)
        case virtual(String)
    }

    private var flat: Bool { storages.count == 1 }

    private static func encode(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func components(_ raw: String) -> [String]? {
        var p = raw
        if let u = URL(string: raw), u.scheme != nil { p = u.path(percentEncoded: true) }
        if let q = p.firstIndex(of: "?") { p = String(p[..<q]) }
        let comps = p.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        guard let first = comps.first, first == volumeName else { return nil }
        return Array(comps.dropFirst())
    }

    private func href(_ comps: [String], collection: Bool) -> String {
        var s = "/" + Self.encode(volumeName) + "/"
        s += comps.map(Self.encode).joined(separator: "/")
        if collection && !comps.isEmpty { s += "/" }
        return s
    }

    private static func isVirtualName(_ n: String) -> Bool {
        n.hasPrefix("._") || n == ".DS_Store" || n == ".localized" || n == ".metadata_never_index"
            || n == ".Spotlight-V100" || n == ".Trashes" || n == ".fseventsd"
    }

    /// Splits comps into (storage, relative path). nil storage = multi-storage root.
    private func split(_ comps: [String]) -> (MTPStorage?, [String])? {
        if flat { return (storages.first, comps) }
        guard let first = comps.first else { return (nil, []) }
        guard let s = storages.first(where: { $0.displayName == first }) else { return nil }
        return (s, Array(comps.dropFirst()))
    }

    private func list(_ storage: UInt32, _ parent: UInt32) async throws -> [MTPObject] {
        let k = Key(storage: storage, parent: parent)
        if let cached = listings[k], Date().timeIntervalSince(cached.0) < 4 { return cached.1 }
        let l = try await device.list(storage: storage, parent: parent)
        listings[k] = (Date(), l)
        return l
    }

    private func invalidate(_ storage: UInt32, _ parent: UInt32) {
        listings[Key(storage: storage, parent: parent == 0 ? MTPDevice.rootHandle : parent)] = nil
    }

    private func resolve(_ comps: [String]) async throws -> Node? {
        guard let sp = split(comps) else { return nil }
        guard let storage = sp.0 else { return .root }
        let rel = sp.1
        if rel.isEmpty { return .storage(storage) }
        if let last = rel.last, Self.isVirtualName(last) {
            let key = comps.joined(separator: "/")
            return virtualFiles[key] != nil ? .virtual(key) : nil
        }
        var parent = MTPDevice.rootHandle
        var found: MTPObject?
        for (i, name) in rel.enumerated() {
            let kids = try await list(storage.id, parent)
            guard let o = kids.first(where: { $0.name == name })
                    ?? kids.first(where: { $0.name.precomposedStringWithCanonicalMapping == name.precomposedStringWithCanonicalMapping })
            else { return nil }
            if i < rel.count - 1 && !o.isFolder { return nil }
            found = o
            parent = o.handle
        }
        return found.map { .object($0) }
    }

    /// Parent folder (storage + handle) of a path, which must exist.
    private func parentOf(_ comps: [String]) async throws -> (MTPStorage, UInt32)? {
        guard !comps.isEmpty, let node = try await resolve(Array(comps.dropLast())) else { return nil }
        switch node {
        case .storage(let s): return (s, MTPDevice.rootHandle)
        case .object(let o) where o.isFolder:
            guard let s = storages.first(where: { $0.id == o.storageID }) ?? storages.first else { return nil }
            return (s, o.handle)
        default: return nil
        }
    }

    // MARK: - Dispatch

    func handle(_ req: HTTPRequest) async -> HTTPResponse {
        do {
            switch req.method {
            case "OPTIONS":
                return HTTPResponse(status: 200, headers: [
                    ("DAV", "1, 2"), ("MS-Author-Via", "DAV"),
                    ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, COPY, PROPFIND, PROPPATCH, LOCK, UNLOCK"),
                ])
            case "PROPFIND": return try await propfind(req)
            case "GET", "HEAD": return try await get(req)
            case "PUT": return try await put(req)
            case "DELETE": return try await delete(req)
            case "MKCOL": return try await mkcol(req)
            case "MOVE": return try await move(req, copy: false)
            case "COPY": return try await move(req, copy: true)
            case "LOCK": return lock(req)
            case "UNLOCK": return .status(204)
            case "PROPPATCH": return proppatch(req)
            default: return .status(405)
            }
        } catch {
            MTPLog.log("DAV \(req.method) \(req.rawPath) error: \(error)")
            if case MTPError.response(let code, _) = error {
                if code == 0x200C { return .status(507) }
                if code == 0x200F || code == 0x200E { return .status(403) }
                if code == 0x2009 { return .status(404) }
            }
            return .status(500)
        }
    }

    // MARK: PROPFIND

    private static let isoFormatter: ISO8601DateFormatter = ISO8601DateFormatter()

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func entryXML(href: String, name: String, collection: Bool, size: UInt64, modified: Date?,
                          created: Date?, contentType: String?, etag: String?, quota: MTPStorage? = nil) -> String {
        var x = "<D:response><D:href>\(xmlEscape(href))</D:href><D:propstat><D:prop>"
        x += "<D:displayname>\(xmlEscape(name))</D:displayname>"
        x += collection ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        let m = modified ?? Date(timeIntervalSince1970: 0)
        x += "<D:getlastmodified>\(HTTPConnection.httpDate(m))</D:getlastmodified>"
        x += "<D:creationdate>\(Self.isoFormatter.string(from: created ?? m))</D:creationdate>"
        if !collection {
            x += "<D:getcontentlength>\(size)</D:getcontentlength>"
            x += "<D:getcontenttype>\(contentType ?? "application/octet-stream")</D:getcontenttype>"
        }
        if let etag { x += "<D:getetag>\"\(etag)\"</D:getetag>" }
        if let q = quota {
            x += "<D:quota-available-bytes>\(q.freeSpace)</D:quota-available-bytes>"
            x += "<D:quota-used-bytes>\(q.capacity - min(q.freeSpace, q.capacity))</D:quota-used-bytes>"
        }
        x += "<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>"
        x += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        return x
    }

    private func objectXML(_ o: MTPObject, comps: [String]) -> String {
        let type = o.isFolder ? nil : (UTType(filenameExtension: (o.name as NSString).pathExtension)?.preferredMIMEType)
        return entryXML(href: href(comps, collection: o.isFolder), name: o.name, collection: o.isFolder,
                        size: o.size, modified: o.modified, created: o.created, contentType: type,
                        etag: "\(o.handle)-\(o.size)-\(Int(o.modified?.timeIntervalSince1970 ?? 0))")
    }

    private func propfind(_ req: HTTPRequest) async throws -> HTTPResponse {
        guard let comps = components(req.rawPath) else { return .status(404) }
        let depth = req.header("depth") ?? "1"
        if req.header("x-mtp-fresh-quota") != nil { await refreshSpace() }
        guard let node = try await resolve(comps) else { return .status(404) }
        var body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"

        func storageXML(_ s: MTPStorage, _ c: [String]) -> String {
            entryXML(href: href(c, collection: true), name: c.last ?? volumeName, collection: true, size: 0,
                     modified: nil, created: nil, contentType: nil, etag: nil, quota: s)
        }
        func virtualXML(_ key: String, _ c: [String]) -> String {
            let v = virtualFiles[key]
            return entryXML(href: href(c, collection: false), name: c.last ?? "", collection: false,
                            size: UInt64(v?.0.count ?? 0), modified: v?.1, created: v?.1,
                            contentType: "application/octet-stream", etag: nil)
        }
        func virtualChildren(of c: [String]) -> String {
            let prefix = c.joined(separator: "/")
            var x = ""
            for key in virtualFiles.keys {
                let parts = key.split(separator: "/").map(String.init)
                if Array(parts.dropLast()).joined(separator: "/") == prefix, parts.count == c.count + 1 {
                    x += virtualXML(key, parts)
                }
            }
            return x
        }

        switch node {
        case .root:
            body += entryXML(href: href([], collection: true), name: volumeName, collection: true, size: 0,
                             modified: nil, created: nil, contentType: nil, etag: nil, quota: storages.first)
            if depth != "0" { for s in storages { body += storageXML(s, [s.displayName]) } }
        case .storage(let s):
            body += storageXML(s, comps)
            if depth != "0" {
                for o in try await list(s.id, MTPDevice.rootHandle) { body += objectXML(o, comps: comps + [o.name]) }
                body += virtualChildren(of: comps)
            }
        case .object(let o):
            body += objectXML(o, comps: comps)
            if depth != "0" && o.isFolder {
                for k in try await list(o.storageID, o.handle) { body += objectXML(k, comps: comps + [k.name]) }
                body += virtualChildren(of: comps)
            }
        case .virtual(let key):
            body += virtualXML(key, comps)
        }
        body += "</D:multistatus>"
        return HTTPResponse(status: 207, headers: [("Content-Type", "application/xml; charset=utf-8")],
                            body: .data(Data(body.utf8)))
    }

    private func proppatch(_ req: HTTPRequest) -> HTTPResponse {
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(xmlEscape(req.rawPath))</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
        return HTTPResponse(status: 207, headers: [("Content-Type", "application/xml; charset=utf-8")],
                            body: .data(Data(body.utf8)))
    }

    private func lock(_ req: HTTPRequest) -> HTTPResponse {
        let token = "opaquelocktoken:\(UUID().uuidString)"
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth><D:timeout>Second-3600</D:timeout><D:locktoken><D:href>\(token)</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"
        return HTTPResponse(status: 200, headers: [("Content-Type", "application/xml; charset=utf-8"),
                                                    ("Lock-Token", "<\(token)>")],
                            body: .data(Data(body.utf8)))
    }

    // MARK: GET

    private func cachedFile(_ o: MTPObject) async throws -> URL {
        let key = "\(o.handle)-\(o.size)-\(Int(o.modified?.timeIntervalSince1970 ?? 0))"
        if let u = fileCache[key], FileManager.default.fileExists(atPath: u.path) { return u }
        if let t = inflight[key] { return try await t.value }
        let dest = cacheDir.appendingPathComponent(key)
        let dev = device
        let t = Task<URL, Error> {
            try await dev.download(o.handle, size: o.size, to: dest)
            return dest
        }
        inflight[key] = t
        defer { inflight[key] = nil }
        let u = try await t.value
        fileCache[key] = u
        return u
    }

    /// Path the FSKit extension asks for the volume icon; served from a user-chosen file.
    static let volumeIconPath = ".mtpbrowser-volume-icon"

    private func get(_ req: HTTPRequest) async throws -> HTTPResponse {
        if let comps = components(req.rawPath), comps == [Self.volumeIconPath] {
            let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MTPBrowser/DeviceIcon.icns")
            guard let d = try? Data(contentsOf: f) else { return .status(404) }
            return HTTPResponse(status: 200, headers: [("Content-Type", "image/icns")], body: .data(d))
        }
        guard let comps = components(req.rawPath), let node = try await resolve(comps) else { return .status(404) }
        switch node {
        case .virtual(let key):
            let d = virtualFiles[key]?.0 ?? Data()
            return HTTPResponse(status: 200, body: .data(d))
        case .root, .storage:
            return HTTPResponse(status: 200, headers: [("Content-Type", "text/plain")], body: .data(Data()))
        case .object(let o):
            if o.isFolder { return HTTPResponse(status: 200, body: .data(Data())) }
            let mime = UTType(filenameExtension: (o.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            var headers: [(String, String)] = [("Content-Type", mime), ("Accept-Ranges", "bytes"),
                                               ("Last-Modified", HTTPConnection.httpDate(o.modified ?? Date(timeIntervalSince1970: 0))),
                                               ("ETag", "\"\(o.handle)-\(o.size)\"")]
            if req.method == "HEAD" {
                var r = HTTPResponse(status: 200, headers: headers)
                r.contentLengthOverride = o.size
                return r
            }
            let file = try await cachedFile(o)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? o.size
            if let range = req.header("range"), range.hasPrefix("bytes=") {
                let spec = range.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                var start: UInt64 = 0, end: UInt64 = size == 0 ? 0 : size - 1
                if parts.count == 2 {
                    if parts[0].isEmpty, let suffix = UInt64(parts[1]) { start = size > suffix ? size - suffix : 0 }
                    else {
                        start = UInt64(parts[0]) ?? 0
                        if let e = UInt64(parts[1]) { end = min(e, end) }
                    }
                }
                guard start < size, start <= end else {
                    return HTTPResponse(status: 416, headers: [("Content-Range", "bytes */\(size)")])
                }
                headers.append(("Content-Range", "bytes \(start)-\(end)/\(size)"))
                return HTTPResponse(status: 206, headers: headers, body: .file(file, offset: start, length: end - start + 1))
            }
            return HTTPResponse(status: 200, headers: headers, body: .file(file, offset: 0, length: size))
        }
    }

    // MARK: Writes

    private func put(_ req: HTTPRequest) async throws -> HTTPResponse {
        guard let comps = components(req.rawPath), let name = comps.last else { return .status(403) }
        if Self.isVirtualName(name) {
            let d = req.bodyFile.flatMap { try? Data(contentsOf: $0) } ?? req.body
            let key = comps.joined(separator: "/")
            let existed = virtualFiles[key] != nil
            virtualFiles[key] = (d, Date())
            return .status(existed ? 204 : 201)
        }
        guard let pp = try await parentOf(comps) else { return .status(409) }
        let (storage, parent) = pp
        let src: URL
        if let f = req.bodyFile { src = f } else {
            src = cacheDir.appendingPathComponent("put-\(UUID().uuidString)")
            try req.body.write(to: src)
        }
        let existing = try await list(storage.id, parent).first { $0.name == name }
        if let old = existing {
            if old.isFolder { return .status(405) }
            // Upload under a temporary name first, then swap, so a failed write never loses the original.
            // (Only the extension of the real name: the whole name could exceed the 255-byte limit.)
            let ext = (name as NSString).pathExtension
            let temp = ".mtpbrowser-\(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : "." + ext)
            let new = try await device.upload(file: src, name: temp, storage: storage.id, parent: parent)
            do {
                do { try await device.delete(old.handle) } catch MTPError.response(code: 0x2009, _) {}   // already gone
            } catch {
                try? await device.delete(new.handle)     // the original is still there
                throw error
            }
            try await device.rename(new.handle, to: name)
        } else {
            _ = try await device.upload(file: src, name: name, storage: storage.id, parent: parent)
        }
        invalidate(storage.id, parent)
        notifyChanged()
        return .status(existing == nil ? 201 : 204)
    }

    private func delete(_ req: HTTPRequest) async throws -> HTTPResponse {
        guard let comps = components(req.rawPath), let node = try await resolve(comps) else { return .status(404) }
        switch node {
        case .virtual(let key):
            virtualFiles[key] = nil
            // Remove virtual children too
            for k in virtualFiles.keys where k.hasPrefix(key + "/") { virtualFiles[k] = nil }
        case .object(let o):
            try await device.delete(o.handle)
            invalidate(o.storageID, o.parent)
            if o.isFolder { listings.removeAll() }
            let prefix = comps.joined(separator: "/") + "/"
            for k in virtualFiles.keys where k.hasPrefix(prefix) { virtualFiles[k] = nil }
            notifyChanged()
        case .root, .storage:
            return .status(403)
        }
        return .status(204)
    }

    private func mkcol(_ req: HTTPRequest) async throws -> HTTPResponse {
        guard let comps = components(req.rawPath), let name = comps.last else { return .status(403) }
        if try await resolve(comps) != nil { return .status(405) }
        guard let pp = try await parentOf(comps) else { return .status(409) }
        let (storage, parent) = pp
        _ = try await device.createFolder(name: name, storage: storage.id, parent: parent)
        invalidate(storage.id, parent)
        notifyChanged()
        return .status(201)
    }

    private func move(_ req: HTTPRequest, copy: Bool) async throws -> HTTPResponse {
        guard let comps = components(req.rawPath),
              let destHeader = req.header("destination"),
              let dest = components(destHeader), let destName = dest.last else { return .status(400) }
        guard let node = try await resolve(comps) else { return .status(404) }
        let overwrite = (req.header("overwrite") ?? "T").uppercased() != "F"

        if case .virtual(let key) = node {
            let v = virtualFiles[key]
            if !copy { virtualFiles[key] = nil }
            if Self.isVirtualName(destName) { virtualFiles[dest.joined(separator: "/")] = v }
            return .status(201)
        }
        guard case .object(let o) = node else { return .status(403) }
        guard let dp = try await parentOf(dest) else { return .status(409) }
        let (dstStorage, dstParent) = dp

        var replaced = false
        if let existing = try await list(dstStorage.id, dstParent).first(where: { $0.name == destName }),
           existing.handle != o.handle {
            guard overwrite else { return .status(412) }
            try await device.delete(existing.handle)
            replaced = true
        }
        let srcParent = o.parent == 0 ? MTPDevice.rootHandle : o.parent
        if copy {
            guard !o.isFolder else { return .status(501) }
            let newHandle = try await device.copy(o.handle, storage: dstStorage.id, parent: dstParent)
            if destName != o.name, newHandle != 0 { try await device.rename(newHandle, to: destName) }
        } else {
            if dstParent != srcParent || dstStorage.id != o.storageID {
                try await device.move(o.handle, storage: dstStorage.id, parent: dstParent)
            }
            if destName != o.name { try await device.rename(o.handle, to: destName) }
        }
        invalidate(o.storageID, srcParent)
        invalidate(dstStorage.id, dstParent)
        if o.isFolder { listings.removeAll() }
        notifyChanged()
        return .status(replaced ? 204 : 201)
    }

    private nonisolated func notifyChanged() {
        Task { @MainActor in NotificationCenter.default.post(name: .deviceContentChanged, object: nil) }
    }
}

extension Notification.Name {
    static let deviceContentChanged = Notification.Name("MTPBrowser.deviceContentChanged")
}
