import AppKit
import SwiftUI
import MTPKit
import Combine

@MainActor
final class TransferItem: ObservableObject, Identifiable {
    enum Kind { case download, upload }
    enum Status: Equatable { case running, finished, failed(String), cancelled }

    let id = UUID()
    let kind: Kind
    let title: String
    let control = TransferControl()
    @Published var status: Status = .running
    @Published var done: UInt64 = 0
    @Published var total: UInt64 = 0
    @Published var currentFile: String = ""
    @Published var filesDone = 0
    @Published var filesTotal = 0
    /// For the copy window: the copied item's plain name (empty = several items),
    /// the destination folder's display name, and whether the window should show it at all.
    var subject: String?
    var destination: String = ""
    var showsInCopyWindow = true
    /// Copying on the phone itself: MTP reports no byte progress, so show a moving bar + file count.
    @Published var onDevice = false
    /// Local result (for "Finder에서 보기").
    var localURL: URL?
    let started = Date()

    // Bytes completed in previous files of a multi-file job.
    var baseDone: UInt64 = 0

    init(kind: Kind, title: String) {
        self.kind = kind
        self.title = title
    }

    var fraction: Double {
        guard total > 0 else { return status == .finished ? 1 : 0 }
        return min(1, Double(done) / Double(total))
    }

    var isActive: Bool { status == .running }

    var detail: String {
        switch status {
        case .running:
            let speed: String = {
                let secs = Date().timeIntervalSince(started)
                guard secs > 1, done > 0 else { return "" }
                return " — " + Formatters.size(UInt64(Double(done) / secs)) + "/초"
            }()
            return "\(Formatters.size(done)) / \(Formatters.size(total))\(speed)"
        case .finished: return "완료 — \(Formatters.size(total))"
        case .failed(let m): return "실패: \(m)"
        case .cancelled: return "취소됨"
        }
    }

    func cancel() {
        control.cancel()
        if status == .running { status = .cancelled }
    }
}

@MainActor
final class TransferManager: ObservableObject {
    static let shared = TransferManager()

    @Published private(set) var items: [TransferItem] = []
    private var statusSubs = Set<AnyCancellable>()

    var active: [TransferItem] { items.filter(\.isActive) }
    var copyWindowItems: [TransferItem] { items.filter { $0.isActive && $0.showsInCopyWindow }.reversed() }
    var overallFraction: Double {
        let a = active
        let total = a.reduce(UInt64(0)) { $0 + $1.total }
        guard total > 0 else { return 0 }
        return Double(a.reduce(UInt64(0)) { $0 + $1.done }) / Double(total)
    }

    func add(_ item: TransferItem) {
        items.insert(item, at: 0)
        if items.count > 50 { items.removeLast(items.count - 50) }
        // Re-publish status changes so lists of active transfers (copy window, toolbar) update.
        item.$status
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &statusSubs)
        // Wire byte progress (called on the USB queue) back to the main actor.
        item.control.onProgress = { [weak item] done, _ in
            Task { @MainActor in
                guard let item else { return }
                item.done = item.baseDone + done
            }
        }
    }

    func clearFinished() { items.removeAll { !$0.isActive } }
}

// MARK: - Name conflicts

@MainActor
final class ConflictResolver {
    enum Choice { case replace, keepBoth, skip, stop }
    private var remembered: Choice?

    func resolve(name: String, destination: String) -> Choice {
        if let r = remembered { return r }
        let alert = NSAlert()
        alert.messageText = "이름이 “\(name)”인 항목이 이미 \(destination)에 있습니다."
        alert.informativeText = "대치하면 기존 항목을 덮어씁니다."
        alert.addButton(withTitle: "대치")
        alert.addButton(withTitle: "둘 다 유지")
        alert.addButton(withTitle: "건너뛰기")
        alert.addButton(withTitle: "중단")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "모두 적용"
        let r = alert.runModal()
        let choice: Choice
        switch r {
        case .alertFirstButtonReturn: choice = .replace
        case .alertSecondButtonReturn: choice = .keepBoth
        case .alertThirdButtonReturn: choice = .skip
        default: choice = .stop
        }
        if alert.suppressionButton?.state == .on, choice != .stop { remembered = choice }
        return choice
    }

    static func uniqueName(_ name: String, existing: Set<String>) -> String {
        guard existing.contains(name.lowercased()) else { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"
            if !existing.contains(candidate.lowercased()) { return candidate }
            i += 1
        }
    }
}

struct StopTransfer: Error {}

// MARK: - Recursive operations

@MainActor
enum FileOps {
    static var tempRoot: URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("MTPBrowser", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Fresh unique temp folder.
    static func newTempFolder() -> URL {
        let u = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Counts bytes + files below an object (folders are walked).
    static func measure(_ objs: [MTPObject], entry: DeviceEntry) async throws -> (UInt64, Int) {
        var bytes: UInt64 = 0, files = 0
        for o in objs {
            if o.isFolder {
                let kids = try await entry.device.list(storage: o.storageID, parent: o.handle)
                let (b, f) = try await measure(kids, entry: entry)
                bytes += b; files += f
            } else { bytes += o.size; files += 1 }
        }
        return (bytes, files)
    }

    /// Downloads objects (recursively) into `folder`. Returns the local URLs of the top-level items.
    @discardableResult
    static func download(_ objs: [MTPObject], from entry: DeviceEntry, into folder: URL,
                         item: TransferItem, resolver: ConflictResolver?) async throws -> [URL] {
        var results: [URL] = []
        let fm = FileManager.default
        for o in objs {
            if item.control.isCancelled { throw MTPError.cancelled }
            var target = folder.appendingPathComponent(o.name, isDirectory: o.isFolder)
            if fm.fileExists(atPath: target.path), let resolver {
                switch resolver.resolve(name: o.name, destination: "“\(folder.lastPathComponent)”") {
                case .replace: try? fm.removeItem(at: target)
                case .keepBoth:
                    let existing = Set(((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).map { $0.lowercased() })
                    target = folder.appendingPathComponent(ConflictResolver.uniqueName(o.name, existing: existing), isDirectory: o.isFolder)
                case .skip: continue
                case .stop: throw StopTransfer()
                }
            }
            if o.isFolder {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                let kids = try await entry.device.list(storage: o.storageID, parent: o.handle)
                try await download(kids, from: entry, into: target, item: item, resolver: resolver)
            } else {
                item.currentFile = o.name
                try await entry.device.download(o.handle, size: o.size, to: target, control: item.control)
                if let m = o.modified { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: target.path) }
                item.baseDone += o.size
                item.done = item.baseDone
                item.filesDone += 1
            }
            results.append(target)
        }
        return results
    }

    static func localMeasure(_ urls: [URL]) -> (UInt64, Int) {
        var bytes: UInt64 = 0, files = 0
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
                while let f = e?.nextObject() as? URL {
                    let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if v?.isRegularFile == true { bytes += UInt64(v?.fileSize ?? 0); files += 1 }
                }
            } else {
                bytes += UInt64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0); files += 1
            }
        }
        return (bytes, files)
    }

    /// Uploads local files/folders into a device folder.
    static func upload(_ urls: [URL], to entry: DeviceEntry, storage: UInt32, parent: UInt32,
                       existing: [MTPObject], item: TransferItem, resolver: ConflictResolver) async throws {
        let fm = FileManager.default
        var names = Set(existing.map { $0.name.lowercased() })
        for u in urls {
            if item.control.isCancelled { throw MTPError.cancelled }
            var name = u.lastPathComponent
            if name == ".DS_Store" { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }

            var replacing: MTPObject?
            if names.contains(name.lowercased()) {
                let dup = existing.first { $0.name.lowercased() == name.lowercased() }
                // Merge into an existing folder of the same name without asking (like a copy into it).
                if isDir.boolValue, let dup, dup.isFolder {
                    let kids = try await entry.device.list(storage: storage, parent: dup.handle)
                    let children = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                    try await upload(children, to: entry, storage: storage, parent: dup.handle,
                                     existing: kids, item: item, resolver: resolver)
                    continue
                }
                switch resolver.resolve(name: name, destination: "이 폴더") {
                case .replace:
                    if !isDir.boolValue, let dup, !dup.isFolder {
                        // Upload under a temporary name first; only drop the original once the copy landed.
                        replacing = dup
                    } else if let dup { try await entry.device.delete(dup.handle) }
                case .keepBoth: name = ConflictResolver.uniqueName(name, existing: names)
                case .skip: continue
                case .stop: throw StopTransfer()
                }
            }
            names.insert(name.lowercased())

            if isDir.boolValue {
                let folder = try await entry.device.createFolder(name: name, storage: storage, parent: parent)
                let children = (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                try await upload(children, to: entry, storage: storage, parent: folder.handle,
                                 existing: [], item: item, resolver: resolver)
            } else {
                item.currentFile = name
                let size = UInt64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if let old = replacing {
                    let tempName = ".mtpbrowser-\(UUID().uuidString.prefix(8))-" + name
                    let new = try await entry.device.upload(file: u, name: tempName, storage: storage, parent: parent, control: item.control)
                    try await entry.device.delete(old.handle)
                    try await entry.device.rename(new.handle, to: name)
                } else {
                    _ = try await entry.device.upload(file: u, name: name, storage: storage, parent: parent, control: item.control)
                }
                item.baseDone += size
                item.done = item.baseDone
                item.filesDone += 1
            }
        }
    }
}
