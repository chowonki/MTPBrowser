import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MTPKit

// MARK: - Sorting / display helpers

extension MTPObject {
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    var utType: UTType {
        if isFolder { return .folder }
        return UTType(filenameExtension: fileExtension) ?? .data
    }

    var sortDate: Date { modified ?? created ?? .distantPast }
    var sortSize: UInt64 { isFolder ? 0 : size }
    var kindName: String { Formatters.kind(of: self) }
    var isHidden: Bool { name.hasPrefix(".") }

    var isImage: Bool { utType.conforms(to: .image) }
    var isMovie: Bool { utType.conforms(to: .movie) || utType.conforms(to: .video) }
    var canHaveThumbnail: Bool { !isFolder && (isImage || isMovie) }
}

enum Formatters {
    private static var kindCache: [String: String] = [:]

    static func kind(of obj: MTPObject) -> String {
        if obj.isFolder { return "폴더" }
        let ext = obj.fileExtension
        if let k = kindCache[ext] { return k }
        let k = UTType(filenameExtension: ext)?.localizedDescription ?? (ext.isEmpty ? "문서" : "\(ext.uppercased()) 파일")
        kindCache[ext] = k
        return k
    }

    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    static func size(of obj: MTPObject) -> String { obj.isFolder ? "--" : size(obj.size) }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR")
        f.dateStyle = .none; f.timeStyle = .short; return f
    }()
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy년 M월 d일 a h:mm"; return f
    }()
    private static let longFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ko_KR")
        f.dateStyle = .full; f.timeStyle = .medium; return f
    }()

    /// Finder-style: "오늘 오후 3:21", "어제 오전 9:02", "2025년 3월 2일 오후 1:10".
    static func date(_ d: Date?) -> String {
        guard let d, d > Date(timeIntervalSince1970: 86400) else { return "--" }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "오늘 " + timeFmt.string(from: d) }
        if cal.isDateInYesterday(d) { return "어제 " + timeFmt.string(from: d) }
        return dateFmt.string(from: d)
    }

    static func longDate(_ d: Date?) -> String {
        guard let d, d > Date(timeIntervalSince1970: 86400) else { return "--" }
        return longFmt.string(from: d)
    }

    static func bytesDetail(_ n: UInt64) -> String {
        let nf = NumberFormatter(); nf.numberStyle = .decimal
        return "\(nf.string(from: NSNumber(value: n)) ?? "\(n)")바이트"
    }
}

// MARK: - Icons

@MainActor
enum FileIcons {
    private static var cache: [String: NSImage] = [:]

    private static let specialFolders: [String: String] = [
        "download": "DownloadsFolder", "downloads": "DownloadsFolder",
        "documents": "DocumentsFolderIcon",
        "pictures": "PicturesFolderIcon", "dcim": "PicturesFolderIcon",
        "movies": "MovieFolderIcon",
        "music": "MusicFolderIcon",
        "desktop": "DesktopFolderIcon",
    ]

    static func icon(for obj: MTPObject) -> NSImage {
        if obj.isFolder { return folderIcon(named: obj.name) }
        let key = "ext:" + obj.fileExtension
        if let i = cache[key] { return i }
        let i = NSWorkspace.shared.icon(for: obj.utType)
        cache[key] = i
        return i
    }

    static func folderIcon(named name: String = "") -> NSImage {
        let lower = name.lowercased()
        if let file = specialFolders[lower] {
            let key = "special:" + file
            if let i = cache[key] { return i }
            let path = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/\(file).icns"
            if let i = NSImage(contentsOfFile: path) { cache[key] = i; return i }
        }
        if let i = cache["folder"] { return i }
        let i = NSWorkspace.shared.icon(for: .folder)
        cache["folder"] = i
        return i
    }

    static func symbol(for storage: MTPStorage) -> String {
        storage.isRemovable ? "sdcard" : "internaldrive"
    }
}

// MARK: - Thumbnails

@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    private var failed = Set<String>()
    private var inflight: [String: Task<NSImage?, Never>] = [:]

    init() { cache.countLimit = 1500 }

    func cached(device: String, handle: UInt32) -> NSImage? {
        cache.object(forKey: "\(device)#\(handle)" as NSString)
    }

    func thumbnail(for obj: MTPObject, entry: DeviceEntry) async -> NSImage? {
        let key = "\(entry.id)#\(obj.handle)"
        if let i = cache.object(forKey: key as NSString) { return i }
        if failed.contains(key) { return nil }
        if let t = inflight[key] { return await t.value }
        let device = entry.device
        let t = Task<NSImage?, Never> {
            guard let data = try? await device.thumbnail(obj.handle), !data.isEmpty else { return nil }
            return NSImage(data: data)
        }
        inflight[key] = t
        let img = await t.value
        inflight[key] = nil
        if let img { cache.setObject(img, forKey: key as NSString) } else { failed.insert(key) }
        return img
    }
}
