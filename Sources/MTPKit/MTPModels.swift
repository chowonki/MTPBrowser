import Foundation

public struct MTPDeviceInfo: Sendable, Hashable {
    public var manufacturer: String
    public var model: String
    public var deviceVersion: String
    public var serial: String
    public var vendorExtension: String
    public var operations: Set<UInt16>
    public var objectProperties: Set<UInt16> = []
    /// MTP "Device Friendly Name" (property 0xD402) — the name the user gave the phone.
    public var friendlyName: String = ""

    public func supports(_ op: UInt16) -> Bool { operations.contains(op) }
}

public struct MTPStorage: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public var storageType: UInt16
    public var filesystemType: UInt16
    public var accessCapability: UInt16
    public var capacity: UInt64
    public var freeSpace: UInt64
    public var storageDescription: String
    public var volumeIdentifier: String

    public var isRemovable: Bool { storageType == 0x0004 || storageType == 0x0002 }
    public var isReadOnly: Bool { accessCapability != 0 }

    public var displayName: String {
        let d = storageDescription.trimmingCharacters(in: .whitespaces)
        if !d.isEmpty { return d }
        return isRemovable ? "SD 카드" : "내장 메모리"
    }
}

public struct MTPObject: Identifiable, Hashable, Sendable {
    public let handle: UInt32
    public var storageID: UInt32
    public var parent: UInt32
    public var name: String
    public var format: UInt16
    public var size: UInt64
    public var created: Date?
    public var modified: Date?
    public var associationType: UInt16
    public var thumbFormat: UInt16
    public var imageWidth: UInt32
    public var imageHeight: UInt32

    public var id: UInt32 { handle }
    public var isFolder: Bool { format == MTPFormat.association }
    public var hasThumbnail: Bool { thumbFormat != 0 && thumbFormat != 0x3000 }

    public init(handle: UInt32, storageID: UInt32, parent: UInt32, name: String, format: UInt16,
                size: UInt64, created: Date? = nil, modified: Date? = nil,
                associationType: UInt16 = 0, thumbFormat: UInt16 = 0,
                imageWidth: UInt32 = 0, imageHeight: UInt32 = 0) {
        self.handle = handle; self.storageID = storageID; self.parent = parent
        self.name = name; self.format = format; self.size = size
        self.created = created; self.modified = modified
        self.associationType = associationType; self.thumbFormat = thumbFormat
        self.imageWidth = imageWidth; self.imageHeight = imageHeight
    }

    /// Parses an ObjectInfo dataset (PTP 1.1 §5.5.2).
    init(handle: UInt32, objectInfo bytes: [UInt8]) throws {
        var r = PTPReader(bytes)
        let storage = try r.u32()
        let format = try r.u16()
        _ = try r.u16()              // protection status
        let size32 = try r.u32()
        let thumbFormat = try r.u16()
        _ = try r.u32()              // thumb size
        _ = try r.u32(); _ = try r.u32() // thumb w/h
        let w = try r.u32(), h = try r.u32()
        _ = try r.u32()              // bit depth
        let parent = try r.u32()
        let assoc = try r.u16()
        _ = try r.u32()              // association desc
        _ = try r.u32()              // sequence
        let name = try r.string()
        let created = (try? r.string()).flatMap(PTPDate.parse)
        let modified = (try? r.string()).flatMap(PTPDate.parse)
        self.init(handle: handle, storageID: storage, parent: parent, name: name, format: format,
                  size: UInt64(size32), created: created, modified: modified,
                  associationType: assoc, thumbFormat: thumbFormat, imageWidth: w, imageHeight: h)
    }
}

/// Progress + cancellation shared between the UI and a running transfer.
public final class TransferControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    public var onProgress: (@Sendable (_ done: UInt64, _ total: UInt64) -> Void)?

    public init(onProgress: (@Sendable (UInt64, UInt64) -> Void)? = nil) { self.onProgress = onProgress }

    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    public func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
}
