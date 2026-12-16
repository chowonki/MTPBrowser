import Foundation

struct PTPResponse {
    var code: UInt16
    var params: [UInt32]
}

/// Source of bytes for a data-out phase.
protocol PTPDataSource: AnyObject {
    var totalLength: UInt64 { get }
    /// Fills up to `max` bytes at `buf`, returns bytes written (0 = EOF).
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int
}

final class BytesSource: PTPDataSource {
    let bytes: [UInt8]
    var pos = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var totalLength: UInt64 { UInt64(bytes.count) }
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        let n = min(max, bytes.count - pos)
        guard n > 0 else { return 0 }
        bytes.withUnsafeBytes { src in buf.copyMemory(from: src.baseAddress!.advanced(by: pos), byteCount: n) }
        pos += n
        return n
    }
}

final class FileSource: PTPDataSource {
    let handle: FileHandle
    let totalLength: UInt64
    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        totalLength = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
    }
    deinit { try? handle.close() }
    func read(into buf: UnsafeMutableRawPointer, max: Int) throws -> Int {
        // The whole upload is one block on a serial queue, so without a pool of its own every
        // chunk read here would stay in memory until the file is done.
        try autoreleasepool {
            guard let d = try handle.read(upToCount: max), !d.isEmpty else { return 0 }
            d.withUnsafeBytes { buf.copyMemory(from: $0.baseAddress!, byteCount: d.count) }
            return d.count
        }
    }
}

/// Sink for a data-in phase.
protocol PTPDataSink: AnyObject {
    func begin(total: UInt64?) throws
    func write(_ ptr: UnsafeRawPointer, count: Int) throws
}

final class BytesSink: PTPDataSink {
    var bytes: [UInt8] = []
    func begin(total: UInt64?) throws { if let t = total, t < 64 << 20 { bytes.reserveCapacity(Int(t)) } }
    func write(_ ptr: UnsafeRawPointer, count: Int) throws {
        bytes.append(contentsOf: UnsafeRawBufferPointer(start: ptr, count: count))
    }
}

final class FileSink: PTPDataSink {
    let handle: FileHandle
    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }
    deinit { try? handle.close() }
    func begin(total: UInt64?) throws {}
    func write(_ ptr: UnsafeRawPointer, count: Int) throws {
        try autoreleasepool {
            try handle.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: count, deallocator: .none))
        }
    }
}

/// One MTP session with one device. All USB traffic runs on a private serial queue;
/// the public API is async.
public final class MTPDevice: @unchecked Sendable {
    public let candidate: MTPDeviceCandidate
    public private(set) var info: MTPDeviceInfo?

    private let queue: DispatchQueue
    private let transport: USBTransport
    private var transactionID: UInt32 = 1
    private var sessionOpen = false
    private var propListWorks: Bool? = nil

    private static let chunk = 512 * 1024
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: MTPDevice.chunk + 64, alignment: 64)

    public init(candidate: MTPDeviceCandidate) {
        self.candidate = candidate
        self.transport = USBTransport(candidate: candidate)
        self.queue = DispatchQueue(label: "mtp.\(candidate.id)", qos: .userInitiated)
    }

    deinit {
        transport.close()
        buffer.deallocate()
    }

    // MARK: Async plumbing

    private func run<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: Session

    public func connect() async throws -> MTPDeviceInfo {
        try await run { [self] in
            try transport.open()
            MTPLog.log("opened \(candidate.displayName) ep in=\(candidate.epIn) out=\(candidate.epOut) mps=\(candidate.maxPacketSize)")
            // The first command can time out when the phone's MTP responder is stuck in a transaction
            // another program left open (typically macOS' camera daemon, killed above while it was
            // talking to the phone). A USB port reset + re-open clears it; the softer PTP reset is
            // only a fallback (in testing the stuck phone ignored it).
            var attempt = 0
            while true {
                do {
                    var info = try _getDeviceInfo()
                    MTPLog.log("device info: \(info.manufacturer) \(info.model) ops=\(info.operations.count) copy=\(info.supports(PTPOp.copyObject)) move=\(info.supports(PTPOp.moveObject)) ops=\(info.operations.sorted().map { String(format: "%04X", $0) }.joined(separator: ","))")
                    try _openSession()
                    info.friendlyName = _friendlyName(info)
                    MTPLog.log("friendly name: \(info.friendlyName)")
                    self.info = info
                    return info
                } catch let e as USBError where !e.isDisconnected && attempt < 3 {
                    attempt += 1
                    MTPLog.log("connect attempt \(attempt) failed: \(e.localizedDescription)")
                    sessionOpen = false
                    if attempt == 2 {
                        transport.recover()
                        Thread.sleep(forTimeInterval: 0.5)
                    } else {
                        transport.resetAndClose()
                        Thread.sleep(forTimeInterval: 1.5)
                        try transport.open()
                    }
                }
            }
        }
    }

    public func disconnect() async {
        _ = try? await run { [self] in
            if sessionOpen { _ = try? transact(PTPOp.closeSession) }
            sessionOpen = false
            transport.close()
        }
    }

    private func _getDeviceInfo() throws -> MTPDeviceInfo {
        let sink = BytesSink()
        // GetDeviceInfo is allowed outside a session; transaction ID 0.
        _ = try transact(PTPOp.getDeviceInfo, dataIn: sink, forceTID: 0)
        var r = PTPReader(sink.bytes)
        _ = try r.u16()                // standard version
        _ = try r.u32()                // vendor extension ID
        _ = try r.u16()                // vendor extension version
        let ext = try r.string()
        _ = try r.u16()                // functional mode
        let ops = try r.u16Array()
        _ = try r.u16Array()           // events
        _ = try r.u16Array()           // device props
        _ = try r.u16Array()           // capture formats
        _ = try r.u16Array()           // playback formats
        let manufacturer = try r.string()
        let model = try r.string()
        let version = try r.string()
        let serial = (try? r.string()) ?? ""
        return MTPDeviceInfo(manufacturer: manufacturer, model: model, deviceVersion: version,
                             serial: serial, vendorExtension: ext, operations: Set(ops))
    }

    /// Reads the Device Friendly Name property (0xD402); empty when unsupported.
    private func _friendlyName(_ info: MTPDeviceInfo) -> String {
        guard info.supports(PTPOp.getDevicePropValue) else { return "" }
        let sink = BytesSink()
        guard (try? transact(PTPOp.getDevicePropValue, [0xD402], dataIn: sink)) != nil else { return "" }
        var r = PTPReader(sink.bytes)
        return ((try? r.string()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func _openSession() throws {
        transactionID = 1
        do {
            _ = try transact(PTPOp.openSession, [1], forceTID: 0)
        } catch MTPError.response(let code, _) where code == PTPResponseCode.sessionAlreadyOpen {
            // A previous run left the session open — close and reopen to reset transaction IDs.
            _ = try? transact(PTPOp.closeSession)
            transactionID = 1
            _ = try transact(PTPOp.openSession, [1], forceTID: 0)
        }
        sessionOpen = true
    }

    // MARK: Storage

    public func storages() async throws -> [MTPStorage] {
        try await run { [self] in
            let sink = BytesSink()
            _ = try transact(PTPOp.getStorageIDs, dataIn: sink)
            var r = PTPReader(sink.bytes)
            MTPLog.log("GetStorageIDs raw \(sink.bytes.count) bytes: \(sink.bytes.prefix(32).map { String(format: "%02x", $0) }.joined())")
            let ids = try r.u32Array().filter { $0 & 0xFFFF != 0 } // lower 16 bits 0 = not present
            return try ids.map { try _storageInfo($0) }
        }
    }

    public func storageInfo(_ id: UInt32) async throws -> MTPStorage {
        try await run { [self] in try _storageInfo(id) }
    }

    private func _storageInfo(_ id: UInt32) throws -> MTPStorage {
        let sink = BytesSink()
        _ = try transact(PTPOp.getStorageInfo, [id], dataIn: sink)
        var r = PTPReader(sink.bytes)
        let type = try r.u16()
        let fs = try r.u16()
        let access = try r.u16()
        let capacity = try r.u64()
        let free = try r.u64()
        _ = try? r.u32()               // free space in objects
        let desc = (try? r.string()) ?? ""
        let volume = (try? r.string()) ?? ""
        return MTPStorage(id: id, storageType: type, filesystemType: fs, accessCapability: access,
                          capacity: capacity, freeSpace: free,
                          storageDescription: desc, volumeIdentifier: volume)
    }

    // MARK: Listing

    public static let rootHandle: UInt32 = 0xFFFF_FFFF

    /// Lists the children of `parent` (use `rootHandle` for the storage root).
    public func list(storage: UInt32, parent: UInt32) async throws -> [MTPObject] {
        try await run { [self] in try _list(storage: storage, parent: parent) }
    }

    private func _handles(storage: UInt32, parent: UInt32) throws -> [UInt32] {
        let sink = BytesSink()
        _ = try transact(PTPOp.getObjectHandles, [storage, 0, parent], dataIn: sink)
        var r = PTPReader(sink.bytes)
        return try r.u32Array()
    }

    private func _list(storage: UInt32, parent: UInt32) throws -> [MTPObject] {
        let handles = try _handles(storage: storage, parent: parent)
        if handles.isEmpty { return [] }

        // Fast path: one GetObjectPropList for the whole folder (Android supports depth 1).
        if parent != Self.rootHandle, propListWorks != false, info?.supports(PTPOp.getObjectPropList) == true,
           handles.count > 8 {
            if let objs = try? _propList(parent: parent, storage: storage), !objs.isEmpty {
                let wanted = Set(handles)
                let filtered = objs.filter { wanted.contains($0.handle) }
                if filtered.count >= handles.count * 9 / 10 {
                    propListWorks = true
                    // Fill anything the prop list missed.
                    let got = Set(filtered.map(\.handle))
                    var all = filtered
                    for h in handles where !got.contains(h) { if let o = try? _objectInfo(h) { all.append(o) } }
                    return all
                }
            }
            propListWorks = false
        }
        var result: [MTPObject] = []
        result.reserveCapacity(handles.count)
        for h in handles {
            do { result.append(try _objectInfo(h)) }
            catch let e as USBError { throw e }
            catch { continue } // object vanished meanwhile
        }
        return result
    }

    private func _propList(parent: UInt32, storage: UInt32) throws -> [MTPObject] {
        let sink = BytesSink()
        _ = try transact(PTPOp.getObjectPropList, [parent, 0, 0xFFFF_FFFF, 0, 1], dataIn: sink)
        var r = PTPReader(sink.bytes)
        let count = Int(try r.u32())
        var objs: [UInt32: MTPObject] = [:]
        var order: [UInt32] = []
        for _ in 0..<count {
            let handle = try r.u32()
            let prop = try r.u16()
            let type = try r.u16()
            let value = try r.value(ofType: type)
            if objs[handle] == nil {
                objs[handle] = MTPObject(handle: handle, storageID: storage, parent: parent, name: "", format: 0, size: 0)
                order.append(handle)
            }
            switch prop {
            case MTPProp.storageID: if let v = value as? UInt64 { objs[handle]?.storageID = UInt32(v) }
            case MTPProp.objectFormat: if let v = value as? UInt64 { objs[handle]?.format = UInt16(v) }
            case MTPProp.objectSize: if let v = value as? UInt64 { objs[handle]?.size = v }
            case MTPProp.fileName: if let v = value as? String { objs[handle]?.name = v }
            case MTPProp.dateCreated: if let v = value as? String { objs[handle]?.created = PTPDate.parse(v) }
            case MTPProp.dateModified: if let v = value as? String { objs[handle]?.modified = PTPDate.parse(v) }
            case MTPProp.parent: if let v = value as? UInt64 { objs[handle]?.parent = UInt32(v) }
            default: break
            }
        }
        return order.compactMap { objs[$0] }.filter { !$0.name.isEmpty && $0.handle != parent }
    }

    public func objectInfo(_ handle: UInt32) async throws -> MTPObject {
        try await run { [self] in try _objectInfo(handle) }
    }

    private func _objectInfo(_ handle: UInt32) throws -> MTPObject {
        let sink = BytesSink()
        _ = try transact(PTPOp.getObjectInfo, [handle], dataIn: sink)
        var obj = try MTPObject(handle: handle, objectInfo: sink.bytes)
        if obj.size == 0xFFFF_FFFF, !obj.isFolder {
            // >4 GB file: ask for the 64-bit size property.
            let s = BytesSink()
            if (try? transact(PTPOp.getObjectPropValue, [handle, UInt32(MTPProp.objectSize)], dataIn: s)) != nil {
                var r = PTPReader(s.bytes)
                if let v = try? r.u64() { obj.size = v }
            }
        }
        return obj
    }

    // MARK: Transfer

    public func download(_ handle: UInt32, size: UInt64, to url: URL, control: TransferControl? = nil) async throws {
        try await run { [self] in
            let sink = try FileSink(url: url)
            do {
                _ = try transact(PTPOp.getObject, [handle], dataIn: sink, control: control, expectedTotal: size)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
    }

    public func thumbnail(_ handle: UInt32) async throws -> Data {
        try await run { [self] in
            let sink = BytesSink()
            _ = try transact(PTPOp.getThumb, [handle], dataIn: sink)
            return Data(sink.bytes)
        }
    }

    /// Uploads a local file. Returns the new object.
    public func upload(file url: URL, name: String, storage: UInt32, parent: UInt32,
                       control: TransferControl? = nil) async throws -> MTPObject {
        try await run { [self] in
            let source = try FileSource(url: url)
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let mod = attrs?[.modificationDate] as? Date ?? Date()
            let created = attrs?[.creationDate] as? Date ?? mod
            let format = MTPFormat.forFileName(name)
            let info = objectInfoDataset(storage: storage, parent: parent, name: name,
                                         format: format, size: source.totalLength,
                                         created: created, modified: mod)
            let resp = try transact(PTPOp.sendObjectInfo, [storage, parent], dataOut: BytesSource(info))
            guard resp.params.count >= 3 else { throw MTPError.protocolError("새 파일 핸들을 받지 못했습니다") }
            let handle = resp.params[2]
            _ = try transact(PTPOp.sendObject, dataOut: source, control: control)
            return MTPObject(handle: handle, storageID: storage,
                             parent: parent == Self.rootHandle ? 0 : parent, name: name,
                             format: format, size: source.totalLength, created: created, modified: mod)
        }
    }

    public func createFolder(name: String, storage: UInt32, parent: UInt32) async throws -> MTPObject {
        try await run { [self] in
            let info = objectInfoDataset(storage: storage, parent: parent, name: name,
                                         format: MTPFormat.association, size: 0,
                                         created: Date(), modified: Date())
            let resp = try transact(PTPOp.sendObjectInfo, [storage, parent], dataOut: BytesSource(info))
            guard resp.params.count >= 3 else { throw MTPError.protocolError("새 폴더 핸들을 받지 못했습니다") }
            return MTPObject(handle: resp.params[2], storageID: storage,
                             parent: parent == Self.rootHandle ? 0 : parent, name: name,
                             format: MTPFormat.association, size: 0, created: Date(), modified: Date(),
                             associationType: 1)
        }
    }

    public func delete(_ handle: UInt32) async throws {
        try await run { [self] in _ = try transact(PTPOp.deleteObject, [handle, 0]) }
    }

    public func rename(_ handle: UInt32, to name: String) async throws {
        try await run { [self] in
            var w = PTPWriter(); w.string(name)
            _ = try transact(PTPOp.setObjectPropValue, [handle, UInt32(MTPProp.fileName)], dataOut: BytesSource(w.bytes))
        }
    }

    public var supportsMove: Bool { info?.supports(PTPOp.moveObject) ?? false }
    public var supportsCopy: Bool { info?.supports(PTPOp.copyObject) ?? false }
    public var supportsRename: Bool { info?.supports(PTPOp.setObjectPropValue) ?? false }

    public func move(_ handle: UInt32, storage: UInt32, parent: UInt32) async throws {
        try await run { [self] in _ = try transact(PTPOp.moveObject, [handle, storage, parent]) }
    }

    public func copy(_ handle: UInt32, storage: UInt32, parent: UInt32) async throws -> UInt32 {
        try await run { [self] in
            let r = try transact(PTPOp.copyObject, [handle, storage, parent])
            return r.params.first ?? 0
        }
    }

    private func objectInfoDataset(storage: UInt32, parent: UInt32, name: String, format: UInt16,
                                   size: UInt64, created: Date, modified: Date) -> [UInt8] {
        var w = PTPWriter()
        w.u32(storage)
        w.u16(format)
        w.u16(0)                                  // protection
        w.u32(size >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(size))
        w.u16(0); w.u32(0); w.u32(0); w.u32(0)    // thumb format/size/w/h
        w.u32(0); w.u32(0); w.u32(0)              // image w/h/depth
        w.u32(parent == Self.rootHandle ? 0 : parent)
        w.u16(format == MTPFormat.association ? 1 : 0)
        w.u32(0)                                  // association desc
        w.u32(0)                                  // sequence
        w.string(name)
        w.string(PTPDate.string(created))
        w.string(PTPDate.string(modified))
        w.string("")                              // keywords
        return w.bytes
    }

    // MARK: - PTP transaction engine

    private func nextTID() -> UInt32 {
        let t = transactionID
        transactionID = transactionID &+ 1
        if transactionID == 0 || transactionID == 0xFFFF_FFFF { transactionID = 1 }
        return t
    }

    @discardableResult
    private func transact(_ op: UInt16, _ params: [UInt32] = [],
                          dataOut: PTPDataSource? = nil, dataIn: PTPDataSink? = nil,
                          control: TransferControl? = nil, expectedTotal: UInt64? = nil,
                          forceTID: UInt32? = nil) throws -> PTPResponse {
        let tid = forceTID ?? nextTID()

        // 1. Command
        var cmd = PTPWriter()
        cmd.u32(UInt32(12 + 4 * params.count))
        cmd.u16(PTPContainerType.command.rawValue)
        cmd.u16(op)
        cmd.u32(tid)
        for p in params { cmd.u32(p) }
        try cmd.bytes.withUnsafeBytes { try transport.write($0.baseAddress!, count: $0.count, timeout: 5000) }

        // 2a. Data out
        if let src = dataOut {
            let total = src.totalLength
            let containerLen = 12 + total
            var hdr = PTPWriter()
            hdr.u32(containerLen > 0xFFFF_FFFE ? 0xFFFF_FFFF : UInt32(containerLen))
            hdr.u16(PTPContainerType.data.rawValue)
            hdr.u16(op)
            hdr.u32(tid)
            hdr.bytes.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress!, byteCount: 12) }
            var filled = 12
            var sent: UInt64 = 0
            while true {
                while filled < Self.chunk {
                    let n = try localIO(tid) { try src.read(into: buffer.advanced(by: filled), max: Self.chunk - filled) }
                    if n == 0 { break }
                    filled += n
                }
                if filled == 0 { break }
                if control?.isCancelled == true {
                    transport.cancelTransaction(tid)
                    throw MTPError.cancelled
                }
                try transport.write(buffer, count: filled, timeout: 30000)
                sent += UInt64(filled)
                control?.onProgress?(min(sent > 12 ? sent - 12 : 0, total), total)
                let wasFull = filled == Self.chunk
                filled = 0
                if !wasFull { break }
            }
            if containerLen % UInt64(transport.maxPacket) == 0 { try transport.writeZeroLengthPacket() }
            if op == PTPOp.sendObject { MTPLog.log("SendObject sent=\(sent) containerLen=\(containerLen)") }
        }

        // 2b. Data in (or an early response)
        if let sink = dataIn {
            let n = try readSkippingZLP(timeout: 30000)
            guard n >= 12 else { throw MTPError.protocolError("짧은 응답 (\(n)바이트)") }
            let len = load32(0)
            let type = load16(4)
            if type == PTPContainerType.response.rawValue {
                let resp = parseResponse(count: n)
                if resp.code != PTPResponseCode.ok { throw MTPError.response(code: resp.code, operation: op) }
                try sink.begin(total: 0)
                return resp
            }
            guard type == PTPContainerType.data.rawValue else { throw MTPError.protocolError("예상치 못한 컨테이너 \(type)") }
            let unknownLength = len == 0xFFFF_FFFF
            let total: UInt64 = unknownLength ? (expectedTotal ?? 0) : UInt64(len) - 12
            try sink.begin(total: unknownLength ? expectedTotal : total)
            var received = UInt64(n - 12)
            if n > 12 { try localIO(tid) { try sink.write(buffer.advanced(by: 12), count: n - 12) } }
            control?.onProgress?(received, total)
            var lastWasFull = n == Self.chunk
            while unknownLength ? lastWasFull : received < total {
                if control?.isCancelled == true {
                    transport.cancelTransaction(tid)
                    throw MTPError.cancelled
                }
                let m = try transport.read(into: buffer, capacity: Self.chunk, timeout: 30000)
                if m == 0 { if unknownLength { break } else { continue } }
                try localIO(tid) { try sink.write(buffer, count: m) }
                received += UInt64(m)
                lastWasFull = m == Self.chunk
                control?.onProgress?(received, max(total, received))
            }
            if op == PTPOp.getObject {
                MTPLog.log("GetObject first=\(n) len=\(len) total=\(total) received=\(received)")
            }
        }

        // 3. Response
        for _ in 0..<4 {
            let n = try readSkippingZLP(timeout: dataOut != nil ? 120_000 : 30000)
            guard n >= 12 else { continue }
            guard load16(4) == PTPContainerType.response.rawValue else { continue }
            let resp = parseResponse(count: n)
            if resp.code != PTPResponseCode.ok {
                MTPLog.log("op 0x\(String(op, radix: 16)) → 0x\(String(resp.code, radix: 16))")
                throw MTPError.response(code: resp.code, operation: op)
            }
            return resp
        }
        throw MTPError.protocolError("응답을 받지 못했습니다")
    }

    /// File I/O in the middle of a data phase. If it fails (e.g. the Mac's disk is full), the phone is
    /// told to stop, or the rest of the data would be taken for the answer to the next request.
    private func localIO<T>(_ tid: UInt32, _ body: () throws -> T) throws -> T {
        do { return try body() } catch {
            transport.cancelTransaction(tid)
            throw error
        }
    }

    private func readSkippingZLP(timeout: UInt32) throws -> Int {
        for _ in 0..<3 {
            let n = try transport.read(into: buffer, capacity: Self.chunk, timeout: timeout)
            if n > 0 { return n }
        }
        return 0
    }

    private func load16(_ off: Int) -> UInt16 {
        UInt16(buffer.load(fromByteOffset: off, as: UInt8.self))
            | UInt16(buffer.load(fromByteOffset: off + 1, as: UInt8.self)) << 8
    }
    private func load32(_ off: Int) -> UInt32 {
        UInt32(load16(off)) | UInt32(load16(off + 2)) << 16
    }
    private func parseResponse(count n: Int) -> PTPResponse {
        let code = load16(6)
        var params: [UInt32] = []
        var off = 12
        let len = min(Int(load32(0)), n)
        while off + 4 <= len && params.count < 5 { params.append(load32(off)); off += 4 }
        return PTPResponse(code: code, params: params)
    }
}
