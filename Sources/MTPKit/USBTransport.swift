import Foundation
import CLibUSB

// MARK: - Errors

public struct USBError: Error, LocalizedError, Sendable {
    public let code: Int32
    public let context: String

    public var errorDescription: String? {
        let name = String(cString: libusb_error_name(code))
        return "\(context) (\(name))"
    }

    public var isDisconnected: Bool { code == LIBUSB_ERROR_NO_DEVICE.rawValue }
    public var isTimeout: Bool { code == LIBUSB_ERROR_TIMEOUT.rawValue }
    public var isAccessDenied: Bool {
        code == LIBUSB_ERROR_ACCESS.rawValue || code == LIBUSB_ERROR_BUSY.rawValue
    }
}

// MARK: - libusb context

final class USBContext: @unchecked Sendable {
    static let shared = USBContext()
    let ctx: OpaquePointer?

    private init() {
        var c: OpaquePointer?
        let r = libusb_init(&c)
        ctx = (r == 0) ? c : nil
    }
}

/// Retained reference to a libusb_device.
final class USBDeviceRef: @unchecked Sendable {
    let dev: OpaquePointer
    init(_ dev: OpaquePointer) {
        self.dev = dev
        libusb_ref_device(dev)
    }
    deinit { libusb_unref_device(dev) }
}

// MARK: - Device discovery

/// An MTP/PTP capable USB interface found on the bus.
public struct MTPDeviceCandidate: Identifiable, Hashable, Sendable {
    public let id: String            // "bus-address-vid:pid"
    public let vendorID: UInt16
    public let productID: UInt16
    public let manufacturer: String
    public let product: String
    public let serial: String
    let interfaceNumber: Int32
    let altSetting: Int32
    let epIn: UInt8
    let epOut: UInt8
    let epInt: UInt8
    let maxPacketSize: Int
    let deviceRef: USBDeviceRef

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }

    public var displayName: String {
        let p = product.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty { return p.replacingOccurrences(of: "_", with: " ") }
        let m = manufacturer.trimmingCharacters(in: .whitespaces)
        return m.isEmpty ? "MTP 기기" : m
    }
}

public enum USBScanner {
    private static let lock = NSLock()
    /// Cache of probe results keyed by bus/address/vid/pid so we only open each device once.
    nonisolated(unsafe) private static var cache: [String: MTPDeviceCandidate?] = [:]

    /// Enumerates the bus and returns every MTP / PTP interface. Cheap enough to poll.
    public static func scan() -> [MTPDeviceCandidate] {
        guard let ctx = USBContext.shared.ctx else { return [] }
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(ctx, &list)
        guard count > 0, let list else { return [] }
        defer { libusb_free_device_list(list, 1) }

        lock.lock(); defer { lock.unlock() }
        var seen = Set<String>()
        var result: [MTPDeviceCandidate] = []

        for i in 0..<Int(count) {
            guard let dev = list[i] else { continue }
            var desc = libusb_device_descriptor()
            guard libusb_get_device_descriptor(dev, &desc) == 0 else { continue }
            // Skip hubs.
            if desc.bDeviceClass == 0x09 { continue }
            let key = "\(libusb_get_bus_number(dev))-\(libusb_get_device_address(dev))-"
                + String(format: "%04x:%04x", desc.idVendor, desc.idProduct)
            seen.insert(key)
            if let cached = cache[key] {
                if let c = cached { result.append(c) }
                continue
            }
            let probed = probe(dev: dev, desc: desc, key: key)
            cache[key] = .some(probed)
            if let probed { result.append(probed) }
        }
        // Forget unplugged devices.
        for k in cache.keys where !seen.contains(k) { cache.removeValue(forKey: k) }
        return result
    }

    /// Drops a cached probe result so the device is re-examined on the next scan
    /// (used after the phone switches USB mode, e.g. "charging only" → "file transfer").
    public static func invalidate(_ id: String) {
        lock.lock(); cache.removeValue(forKey: id); lock.unlock()
    }

    private struct IfaceMatch {
        var number: Int32, alt: Int32, epIn: UInt8, epOut: UInt8, epInt: UInt8
        var maxPacket: Int, iInterface: UInt8, isStillImage: Bool
    }

    private static func probe(dev: OpaquePointer, desc: libusb_device_descriptor, key: String) -> MTPDeviceCandidate? {
        var cfgPtr: UnsafeMutablePointer<libusb_config_descriptor>?
        guard libusb_get_active_config_descriptor(dev, &cfgPtr) == 0, let cfg = cfgPtr else { return nil }
        defer { libusb_free_config_descriptor(cfg) }

        var matches: [IfaceMatch] = []
        for i in 0..<Int(cfg.pointee.bNumInterfaces) {
            let iface = cfg.pointee.interface[i]
            for a in 0..<Int(iface.num_altsetting) {
                let alt = iface.altsetting[a]
                let still = alt.bInterfaceClass == 0x06 && alt.bInterfaceSubClass == 0x01
                let vendor = alt.bInterfaceClass == 0xFF
                guard still || vendor else { continue }
                var epIn: UInt8 = 0, epOut: UInt8 = 0, epInt: UInt8 = 0, mps = 512
                for e in 0..<Int(alt.bNumEndpoints) {
                    let ep = alt.endpoint[e]
                    let type = ep.bmAttributes & 0x03
                    let isIn = (ep.bEndpointAddress & 0x80) != 0
                    if type == 2 && isIn && epIn == 0 { epIn = ep.bEndpointAddress; mps = Int(ep.wMaxPacketSize & 0x7FF) }
                    else if type == 2 && !isIn && epOut == 0 { epOut = ep.bEndpointAddress }
                    else if type == 3 && isIn && epInt == 0 { epInt = ep.bEndpointAddress }
                }
                guard epIn != 0, epOut != 0 else { continue }
                matches.append(IfaceMatch(number: Int32(alt.bInterfaceNumber), alt: Int32(alt.bAlternateSetting),
                                          epIn: epIn, epOut: epOut, epInt: epInt,
                                          maxPacket: max(mps, 64), iInterface: alt.iInterface, isStillImage: still))
            }
        }
        guard !matches.isEmpty else { return nil }

        // Need the device open to read string descriptors.
        var handle: OpaquePointer?
        let opened = libusb_open(dev, &handle) == 0
        defer { if opened, let handle { libusb_close(handle) } }

        func string(_ index: UInt8) -> String {
            guard opened, let handle, index != 0 else { return "" }
            var buf = [UInt8](repeating: 0, count: 256)
            let n = libusb_get_string_descriptor_ascii(handle, index, &buf, Int32(buf.count))
            guard n > 0 else { return "" }
            return String(decoding: buf[0..<Int(n)], as: UTF8.self)
        }

        // Prefer an interface explicitly named "MTP"; otherwise a still-image (PTP) interface.
        var chosen: IfaceMatch?
        for m in matches where !m.isStillImage {
            if string(m.iInterface).uppercased().contains("MTP") { chosen = m; break }
        }
        if chosen == nil { chosen = matches.first(where: { $0.isStillImage }) }
        guard let m = chosen else { return nil }

        return MTPDeviceCandidate(
            id: key,
            vendorID: desc.idVendor, productID: desc.idProduct,
            manufacturer: string(desc.iManufacturer),
            product: string(desc.iProduct),
            serial: string(desc.iSerialNumber),
            interfaceNumber: m.number, altSetting: m.alt,
            epIn: m.epIn, epOut: m.epOut, epInt: m.epInt,
            maxPacketSize: m.maxPacket,
            deviceRef: USBDeviceRef(dev))
    }
}

// MARK: - Transport

/// Blocking bulk-pipe transport for one claimed interface. Not thread safe — use from one queue.
final class USBTransport {
    let candidate: MTPDeviceCandidate
    private(set) var handle: OpaquePointer?
    var maxPacket: Int { candidate.maxPacketSize }

    init(candidate: MTPDeviceCandidate) { self.candidate = candidate }

    deinit { close() }

    func open() throws {
        var h: OpaquePointer?
        var r = libusb_open(candidate.deviceRef.dev, &h)
        guard r == 0, let h else { throw USBError(code: r, context: "USB 기기를 열 수 없습니다") }
        handle = h

        // macOS' own camera daemon (ptpcamerad) grabs MTP/PTP phones as soon as they are plugged in
        // and launchd restarts it right after it is killed — so kill it and claim immediately.
        r = libusb_claim_interface(h, candidate.interfaceNumber)
        MTPLog.log("claim interface \(candidate.interfaceNumber) → \(r)")
        if r != 0 {
            MTPLog.log("processes before kill:\n" + Self.suspectProcesses())
            outer: for round in 0..<12 {
                Self.killCameraDaemons()
                for _ in 0..<40 {
                    r = libusb_claim_interface(h, candidate.interfaceNumber)
                    if r == 0 { MTPLog.log("claimed after kill round \(round)"); break outer }
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
        }
        if r != 0 {
            MTPLog.log("claim failed \(r); processes now:\n" + Self.suspectProcesses())
            libusb_close(h); handle = nil
            throw USBError(code: r, context: "다른 앱이 이 기기를 사용 중입니다. 사진·이미지 캡처·Android File Transfer 앱을 종료한 뒤 다시 시도하세요")
        }
        if candidate.altSetting != 0 {
            _ = libusb_set_interface_alt_setting(h, candidate.interfaceNumber, candidate.altSetting)
        }
        _ = libusb_clear_halt(h, candidate.epIn)
        _ = libusb_clear_halt(h, candidate.epOut)
    }

    /// Un-wedges a phone whose MTP responder stopped accepting commands (a previous session was
    /// cut off mid-transaction, or the phone was still starting MTP): PTP class “Device Reset”
    /// request, clear both endpoint halts, and drain anything left on the IN pipe.
    func recover() {
        guard let h = handle else { return }
        let r = libusb_control_transfer(h, 0x21, 0x66, 0, UInt16(candidate.interfaceNumber), nil, 0, 2000)
        _ = libusb_clear_halt(h, candidate.epOut)
        _ = libusb_clear_halt(h, candidate.epIn)
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        var drained = 0
        for _ in 0..<16 {
            var done: Int32 = 0
            let rr = libusb_bulk_transfer(h, candidate.epIn, &buf, Int32(buf.count), &done, 150)
            if rr != 0 || done == 0 { break }
            drained += Int(done)
        }
        MTPLog.log("recover: device reset → \(r), drained \(drained) bytes")
    }

    /// Heavier recovery: USB port reset, then close (the caller re-opens and re-claims).
    func resetAndClose() {
        guard let h = handle else { return }
        let r = libusb_reset_device(h)
        MTPLog.log("recover: usb reset → \(r)")
        close()
    }

    func close() {
        guard let h = handle else { return }
        _ = libusb_release_interface(h, candidate.interfaceNumber)
        libusb_close(h)
        handle = nil
    }

    /// `ps` lines whose command looks like a camera / MTP daemon (diagnostics).
    static func suspectProcesses() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid,user,comm"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let keys = ["camera", "ptp", "mtp", "icd", "imagecapture", "android", "smartswitch", "photo"]
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
            .filter { l in keys.contains { l.lowercased().contains($0) } }
            .joined(separator: "\n")
    }

    static func killCameraDaemons() {
        for name in ["ptpcamerad", "mscamerad-xpc", "icdd"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            p.arguments = ["-9", name]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }

    // MARK: I/O

    func write(_ ptr: UnsafeRawPointer, count: Int, timeout: UInt32) throws {
        guard let h = handle else { throw USBError(code: LIBUSB_ERROR_NO_DEVICE.rawValue, context: "연결 끊김") }
        var offset = 0
        repeat {
            var done: Int32 = 0
            let p = UnsafeMutablePointer(mutating: ptr.advanced(by: offset).assumingMemoryBound(to: UInt8.self))
            let r = libusb_bulk_transfer(h, candidate.epOut, p, Int32(count - offset), &done, timeout)
            if r == LIBUSB_ERROR_PIPE.rawValue { _ = libusb_clear_halt(h, candidate.epOut) }
            guard r == 0 else { throw USBError(code: r, context: "USB 쓰기 실패") }
            offset += Int(done)
        } while offset < count
    }

    func writeZeroLengthPacket() throws {
        guard let h = handle else { return }
        var dummy: UInt8 = 0
        var done: Int32 = 0
        let r = libusb_bulk_transfer(h, candidate.epOut, &dummy, 0, &done, 2000)
        guard r == 0 else { throw USBError(code: r, context: "USB 쓰기 실패") }
    }

    /// Reads one bulk transfer (ends on a short packet or when `capacity` is filled).
    func read(into buf: UnsafeMutableRawPointer, capacity: Int, timeout: UInt32) throws -> Int {
        guard let h = handle else { throw USBError(code: LIBUSB_ERROR_NO_DEVICE.rawValue, context: "연결 끊김") }
        var done: Int32 = 0
        let r = libusb_bulk_transfer(h, candidate.epIn, buf.assumingMemoryBound(to: UInt8.self), Int32(capacity), &done, timeout)
        if r == LIBUSB_ERROR_PIPE.rawValue { _ = libusb_clear_halt(h, candidate.epIn) }
        guard r == 0 else { throw USBError(code: r, context: "USB 읽기 실패") }
        return Int(done)
    }

    func clearHalts() {
        guard let h = handle else { return }
        _ = libusb_clear_halt(h, candidate.epIn)
        _ = libusb_clear_halt(h, candidate.epOut)
    }

    /// PTP class request "Cancel Request" (0x64) followed by Get Device Status polling (0x67).
    func cancelTransaction(_ tid: UInt32) {
        guard let h = handle else { return }
        var req: [UInt8] = [0x01, 0x40,
                            UInt8(tid & 0xFF), UInt8((tid >> 8) & 0xFF),
                            UInt8((tid >> 16) & 0xFF), UInt8((tid >> 24) & 0xFF)]
        let iface = UInt16(candidate.interfaceNumber)
        _ = libusb_control_transfer(h, 0x21, 0x64, 0, iface, &req, 6, 1000)

        // Drain anything still in flight.
        let drain = UnsafeMutableRawPointer.allocate(byteCount: 65536, alignment: 16)
        defer { drain.deallocate() }
        for _ in 0..<64 {
            var done: Int32 = 0
            let r = libusb_bulk_transfer(h, candidate.epIn, drain.assumingMemoryBound(to: UInt8.self), 65536, &done, 150)
            if r != 0 || done == 0 { break }
        }
        for _ in 0..<30 {
            var st = [UInt8](repeating: 0, count: 32)
            let n = libusb_control_transfer(h, 0xA1, 0x67, 0, iface, &st, 32, 1000)
            if n >= 4 {
                let code = UInt16(st[2]) | UInt16(st[3]) << 8
                if code == 0x2001 { break }
            } else { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        clearHalts()
    }
}


/// Debug log, enabled by setting MTP_LOG to a file path.
public enum MTPLog {
    private static let path = ProcessInfo.processInfo.environment["MTP_LOG"]
    private static let lock = NSLock()
    public static func log(_ s: String) {
        guard let path else { return }
        lock.lock(); defer { lock.unlock() }
        let line = "[\(Date())] \(s)\n"
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}
