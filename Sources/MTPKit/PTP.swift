import Foundation

// MARK: - Codes

enum PTPContainerType: UInt16 {
    case command = 1, data = 2, response = 3, event = 4
}

enum PTPOp {
    static let getDeviceInfo: UInt16      = 0x1001
    static let openSession: UInt16        = 0x1002
    static let closeSession: UInt16       = 0x1003
    static let getStorageIDs: UInt16      = 0x1004
    static let getStorageInfo: UInt16     = 0x1005
    static let getObjectHandles: UInt16   = 0x1007
    static let getObjectInfo: UInt16      = 0x1008
    static let getObject: UInt16          = 0x1009
    static let getThumb: UInt16           = 0x100A
    static let deleteObject: UInt16       = 0x100B
    static let sendObjectInfo: UInt16     = 0x100C
    static let sendObject: UInt16         = 0x100D
    static let getDevicePropValue: UInt16 = 0x1015
    static let moveObject: UInt16         = 0x1019
    static let copyObject: UInt16         = 0x101A
    static let getObjectPropValue: UInt16 = 0x9803
    static let setObjectPropValue: UInt16 = 0x9804
    static let getObjectPropList: UInt16  = 0x9805
}

enum PTPResponseCode {
    static let ok: UInt16                  = 0x2001
    static let sessionNotOpen: UInt16      = 0x2003
    static let operationNotSupported: UInt16 = 0x2005
    static let storeFull: UInt16           = 0x200C
    static let storeReadOnly: UInt16       = 0x200E
    static let accessDenied: UInt16        = 0x200F
    static let deviceBusy: UInt16          = 0x2019
    static let sessionAlreadyOpen: UInt16  = 0x201E
    static let transactionCancelled: UInt16 = 0x201F
}

enum MTPProp {
    static let storageID: UInt16    = 0xDC01
    static let objectFormat: UInt16 = 0xDC02
    static let objectSize: UInt16   = 0xDC04
    static let fileName: UInt16     = 0xDC07
    static let dateCreated: UInt16  = 0xDC08
    static let dateModified: UInt16 = 0xDC09
    static let parent: UInt16       = 0xDC0B
}

public enum MTPFormat {
    public static let undefined: UInt16   = 0x3000
    public static let association: UInt16 = 0x3001

    /// Object format code for a file name, so the phone's media index treats uploads correctly.
    public static func forFileName(_ name: String) -> UInt16 {
        switch (name as NSString).pathExtension.lowercased() {
        case "txt", "log", "csv", "md": return 0x3004
        case "html", "htm": return 0x3005
        case "wav": return 0x3008
        case "mp3": return 0x3009
        case "avi": return 0x300A
        case "mpg", "mpeg": return 0x300B
        case "asf": return 0x300C
        case "jpg", "jpeg": return 0x3801
        case "tif", "tiff": return 0x380D
        case "bmp": return 0x3804
        case "gif": return 0x3807
        case "png": return 0x380B
        case "heic", "heif", "webp", "dng": return 0x3000
        case "wma": return 0xB901
        case "ogg": return 0xB902
        case "aac", "m4a": return 0xB903
        case "flac": return 0xB906
        case "wmv": return 0xB981
        case "mp4", "m4v", "mov": return 0xB982
        case "3gp": return 0xB984
        case "pls": return 0xBA14
        default: return 0x3000
        }
    }
}

// MARK: - Errors

public enum MTPError: Error, LocalizedError, Sendable {
    case response(code: UInt16, operation: UInt16)
    case protocolError(String)
    case cancelled
    case notConnected

    public var errorDescription: String? {
        switch self {
        case let .response(code, op):
            let reason: String
            switch code {
            case PTPResponseCode.storeFull: reason = "저장 공간이 부족합니다"
            case PTPResponseCode.storeReadOnly: reason = "읽기 전용 저장소입니다"
            case PTPResponseCode.accessDenied: reason = "접근이 거부되었습니다 (휴대폰 잠금을 해제하세요)"
            case PTPResponseCode.deviceBusy: reason = "기기가 사용 중입니다"
            case PTPResponseCode.operationNotSupported: reason = "기기가 이 작업을 지원하지 않습니다"
            case PTPResponseCode.transactionCancelled: reason = "작업이 취소되었습니다"
            case 0x2009: reason = "파일을 찾을 수 없습니다"
            case 0x2002: reason = "알 수 없는 오류"
            default: reason = "오류 코드 0x" + String(code, radix: 16, uppercase: true)
            }
            return reason + " (작업 0x" + String(op, radix: 16, uppercase: true) + ")"
        case .protocolError(let s): return "MTP 통신 오류: \(s)"
        case .cancelled: return "취소됨"
        case .notConnected: return "기기가 연결되어 있지 않습니다"
        }
    }
}

// MARK: - Little-endian data helpers

struct PTPReader {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw MTPError.protocolError("데이터가 짧습니다") }
        defer { offset += 1 }
        return bytes[offset]
    }
    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw MTPError.protocolError("데이터가 짧습니다") }
        defer { offset += 2 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }
    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw MTPError.protocolError("데이터가 짧습니다") }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(bytes[offset + i]) << (8 * UInt32(i)) }
        offset += 4
        return v
    }
    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw MTPError.protocolError("데이터가 짧습니다") }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[offset + i]) << (8 * UInt64(i)) }
        offset += 8
        return v
    }
    mutating func skip(_ n: Int) throws {
        guard remaining >= n else { throw MTPError.protocolError("데이터가 짧습니다") }
        offset += n
    }
    /// PTP string: u8 char count (incl. NUL) + UTF-16LE.
    mutating func string() throws -> String {
        let n = Int(try u8())
        guard n > 0 else { return "" }
        var units: [UInt16] = []
        units.reserveCapacity(n)
        for _ in 0..<n { units.append(try u16()) }
        while let last = units.last, last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }
    mutating func u16Array() throws -> [UInt16] {
        let n = Int(try u32())
        guard n <= remaining / 2 else { throw MTPError.protocolError("배열 길이 오류") }
        return try (0..<n).map { _ in try u16() }
    }
    mutating func u32Array() throws -> [UInt32] {
        let n = Int(try u32())
        guard n <= remaining / 4 else { throw MTPError.protocolError("배열 길이 오류") }
        return try (0..<n).map { _ in try u32() }
    }

    /// Reads a value of the given PTP datatype; returns integers as UInt64 / Int64, strings as String.
    mutating func value(ofType type: UInt16) throws -> Any {
        switch type {
        case 0x0001: return Int64(Int8(bitPattern: try u8()))
        case 0x0002: return UInt64(try u8())
        case 0x0003: return Int64(Int16(bitPattern: try u16()))
        case 0x0004: return UInt64(try u16())
        case 0x0005: return Int64(Int32(bitPattern: try u32()))
        case 0x0006: return UInt64(try u32())
        case 0x0007: return Int64(bitPattern: try u64())
        case 0x0008: return try u64()
        case 0x0009, 0x000A: let lo = try u64(); try skip(8); return lo
        case 0xFFFF: return try string()
        default:
            if type & 0x4000 != 0 {
                let elem = type & ~0x4000
                let n = Int(try u32())
                var arr: [Any] = []
                for _ in 0..<n { arr.append(try value(ofType: elem)) }
                return arr
            }
            throw MTPError.protocolError("알 수 없는 데이터 형식 0x\(String(type, radix: 16))")
        }
    }
}

struct PTPWriter {
    var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8)) }
    mutating func u32(_ v: UInt32) { for i in 0..<4 { bytes.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
    mutating func u64(_ v: UInt64) { for i in 0..<8 { bytes.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) } }
    mutating func string(_ s: String) {
        if s.isEmpty { u8(0); return }
        var units = Array(s.utf16.prefix(254))
        units.append(0)
        u8(UInt8(units.count))
        for u in units { u16(u) }
    }
}

// MARK: - Dates

enum PTPDate {
    private static let formats = ["yyyyMMdd'T'HHmmss.S", "yyyyMMdd'T'HHmmss", "yyyyMMdd'T'HHmmssZ", "yyyyMMdd'T'HHmmss.SZ"]
    private static let parsers: [DateFormatter] = formats.map {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = $0
        return f
    }
    private static let writer: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f
    }()

    static func parse(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 15 else { return nil }
        for p in parsers { if let d = p.date(from: t) { return d } }
        return parsers[1].date(from: String(t.prefix(15)))
    }

    static func string(_ d: Date) -> String { writer.string(from: d) }
}
