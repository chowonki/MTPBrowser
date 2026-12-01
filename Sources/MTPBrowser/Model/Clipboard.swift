import AppKit
import UniformTypeIdentifiers
import MTPKit

/// What ⌘C copied from a device. The objects stay here (in-process) for pasting inside the app;
/// the general pasteboard gets file promises so the items can also be pasted into Finder.
@MainActor
final class MTPClipboard {
    static let shared = MTPClipboard()
    nonisolated static let markerType = NSPasteboard.PasteboardType("com.chowonki.mtpbrowser.items")

    private(set) var objects: [MTPObject] = []
    private(set) var deviceID: String?
    private var changeCount = -1
    private var providers: [NSFilePromiseProvider] = []
    private var delegates: [PromiseDelegate] = []

    /// True while the pasteboard still holds what we copied (nothing else was copied since).
    var isCurrent: Bool { !objects.isEmpty && NSPasteboard.general.changeCount == changeCount }

    /// Remembers the objects and puts file promises (with our marker) on the pasteboard.
    /// Finder only pastes real files, so `prepareForFinder` then downloads the items and swaps
    /// in their local file URLs.
    func copy(_ objs: [MTPObject], from entry: DeviceEntry) {
        objects = objs
        deviceID = entry.id
        generation += 1
        delegates = objs.map { PromiseDelegate(object: $0, entry: entry) }
        providers = zip(objs, delegates).map { o, d in
            let type = o.isFolder ? UTType.folder.identifier : o.utType.identifier
            return MarkedPromiseProvider(fileType: type, delegate: d)
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(providers)
        changeCount = pb.changeCount
        // Pasting inside the app copies on the phone and needs nothing from the Mac. For a Finder
        // paste the items must be downloaded first: small selections are fetched right away (so ⌘V
        // in Finder works by the time you get there), big ones only once you switch to another app.
        pendingPrepare = (objs, entry, generation)
        observeDeactivation()
        let gen = generation
        Task { @MainActor in
            guard let (bytes, _) = try? await FileOps.measure(objs, entry: entry) else { return }
            guard bytes <= Self.eagerPrepareLimit, let p = pendingPrepare, p.generation == gen, isCurrent else { return }
            pendingPrepare = nil
            prepareForFinder(p.objs, entry: p.entry, generation: gen, showInWindow: !NSApp.isActive)
        }
    }

    /// Selections up to this size are downloaded for Finder as soon as they are copied.
    private static let eagerPrepareLimit: UInt64 = 256 << 20

    private var pendingPrepare: (objs: [MTPObject], entry: DeviceEntry, generation: Int)?
    private var deactivationObserver: NSObjectProtocol?

    private func observeDeactivation() {
        guard deactivationObserver == nil else { return }
        deactivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let cb = MTPClipboard.shared
                guard let p = cb.pendingPrepare else { return }
                cb.pendingPrepare = nil
                guard p.generation == cb.generation, cb.isCurrent else { return }
                cb.prepareForFinder(p.objs, entry: p.entry, generation: p.generation, showInWindow: true)
            }
        }
    }

    private var generation = 0
    private var prepareItem: TransferItem?

    /// Downloads the copied items to a local folder, then (if nothing else was copied meanwhile)
    /// replaces the pasteboard contents with their file URLs so ⌘V in Finder works.
    private func prepareForFinder(_ objs: [MTPObject], entry: DeviceEntry, generation gen: Int, showInWindow: Bool) {
        prepareItem?.control.cancel()
        let title = objs.count == 1 ? "“\(objs[0].name)” 복사 준비" : "\(objs.count)개 항목 복사 준비"
        let item = TransferItem(kind: .download, title: title)
        item.subject = objs.count == 1 ? objs[0].name : nil
        item.destination = "Mac"   // shown while the user waits to paste in Finder
        item.showsInCopyWindow = showInWindow
        prepareItem = item
        TransferManager.shared.add(item)
        Task { @MainActor in
            do {
                let (bytes, files) = try await FileOps.measure(objs, entry: entry)
                item.total = bytes; item.filesTotal = files
                let folder = FileOps.newTempFolder()
                let urls = try await FileOps.download(objs, from: entry, into: folder, item: item, resolver: nil)
                item.status = .finished
                item.done = item.total
                item.localURL = urls.first
                guard gen == generation, isCurrent else {
                    MTPLog.log("clipboard: something else was copied meanwhile; not replacing")
                    return
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects(urls as [NSURL])
                pb.pasteboardItems?.first?.setString("1", forType: Self.markerType)
                changeCount = pb.changeCount
                MTPLog.log("clipboard: ready for Finder \(urls.map(\.lastPathComponent))")
            } catch {
                item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    func clear() {
        prepareItem?.control.cancel()
        pendingPrepare = nil
        objects = []; deviceID = nil; providers = []; delegates = []
        changeCount = -1
    }
}

/// File promise that also carries our marker type, so we can tell our own copies apart.
private final class MarkedPromiseProvider: NSFilePromiseProvider {
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [MTPClipboard.markerType]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == MTPClipboard.markerType ? "1" : super.pasteboardPropertyList(forType: type)
    }
}

/// Fulfils a file promise (paste into Finder) by downloading the object from the device.
private final class PromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let object: MTPObject
    let entry: DeviceEntry

    init(object: MTPObject, entry: DeviceEntry) {
        self.object = object
        self.entry = entry
    }

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        object.name
    }

    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let obj = object, entry = entry
        Task { @MainActor in
            let item = TransferItem(kind: .download, title: obj.name)
            item.subject = obj.name
            item.destination = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
            TransferManager.shared.add(item)
            do {
                let (bytes, files) = try await FileOps.measure([obj], entry: entry)
                item.total = bytes; item.filesTotal = files
                let tmp = FileOps.newTempFolder()
                let got = try await FileOps.download([obj], from: entry, into: tmp, item: item, resolver: nil)
                if let src = got.first {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.moveItem(at: src, to: url)
                }
                item.status = .finished
                item.done = item.total
                item.localURL = url
                completionHandler(nil)
            } catch {
                item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
                completionHandler(error)
            }
        }
    }
}

extension BrowserModel {
    /// ⌘C: copy the selection (or `objs`).
    func copyItems(_ objs: [MTPObject]? = nil) {
        let list = objs ?? selectedItems
        guard !list.isEmpty, let e = entry else { return }
        MTPClipboard.shared.copy(list, from: e)
    }

    /// Something to paste: our own copy, or files copied in Finder.
    var canPaste: Bool {
        guard location != nil else { return false }
        if MTPClipboard.shared.isCurrent { return true }
        return NSPasteboard.general.canReadObject(forClasses: [NSURL.self],
                                                  options: [.urlReadingFileURLsOnly: true])
    }

    /// ⌘V: paste into the current folder.
    func paste() {
        guard location != nil else { return }
        let cb = MTPClipboard.shared
        if cb.isCurrent, let src = devices.entry(cb.deviceID) {
            pasteObjects(cb.objects, from: src)
            return
        }
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            upload(urls, into: nil, chime: true)
        }
    }

    /// ⌥⌘V (여기로 항목 이동): move what was copied into the current folder (same device).
    func moveCopiedHere() {
        let cb = MTPClipboard.shared
        guard cb.isCurrent, let l = location, cb.deviceID == l.deviceID else { paste(); return }
        let payloads = cb.objects.map {
            DragPayload(deviceID: l.deviceID, storageID: $0.storageID, handle: $0.handle, parent: $0.parent,
                        name: $0.name, isFolder: $0.isFolder, size: $0.size)
        }
        cb.clear()
        NSPasteboard.general.clearContents()
        move(payloads, into: nil, chime: true)
    }

    /// Copies device objects into the current folder: on the phone itself when possible
    /// (CopyObject), otherwise through the Mac (download → upload).
    private func pasteObjects(_ objs: [MTPObject], from src: DeviceEntry) {
        guard let l = location, let e = entry, !objs.isEmpty else { return }
        if storage?.isReadOnly == true { errorMessage = "읽기 전용 저장소입니다."; return }
        let dest = l.folder.handle
        let storageID = l.storageID
        let sameDevice = src.id == e.id
        let onDevice = sameDevice && e.device.supportsCopy
        let title = objs.count == 1 ? "“\(objs[0].name)” 복사" : "\(objs.count)개 항목 복사"
        let item = TransferItem(kind: .upload, title: title)
        item.onDevice = onDevice
        item.subject = objs.count == 1 ? objs[0].name : nil
        item.destination = self.title
        transfers.add(item)
        let resolver = ConflictResolver()
        Task {
            do {
                let (bytes, files) = try await FileOps.measure(objs, entry: src)
                item.total = onDevice ? bytes : bytes * 2   // through the Mac: download + upload
                item.filesTotal = files
                let existing = try await e.device.list(storage: storageID, parent: dest)
                var names = Set(existing.map { $0.name.lowercased() })
                for o in objs {
                    if item.control.isCancelled { throw MTPError.cancelled }
                    var name = o.name
                    if names.contains(name.lowercased()) {
                        if sameDevice && o.parent == dest {
                            name = Self.copyName(o.name, existing: names)   // Finder: “이름 복사본”
                        } else {
                            switch resolver.resolve(name: o.name, destination: "이 폴더") {
                            case .replace:
                                if let dup = existing.first(where: { $0.name.lowercased() == o.name.lowercased() }),
                                   dup.handle != o.handle {
                                    try await e.device.delete(dup.handle)
                                }
                            case .keepBoth: name = Self.copyName(o.name, existing: names)
                            case .skip: continue
                            case .stop: throw StopTransfer()
                            }
                        }
                    }
                    names.insert(name.lowercased())
                    if onDevice {
                        do {
                            try await copyOnDevice(o, name: name, storage: storageID, parent: dest, entry: e, item: item)
                            continue
                        } catch is StopTransfer { throw StopTransfer() }
                        catch { MTPLog.log("paste: on-device copy failed (\(error)), going through the Mac") }
                    }
                    try await copyThroughMac(o, name: name, from: src, to: e, storage: storageID, parent: dest, item: item)
                }
                item.status = .finished
                PasteSound.play()
                item.done = item.total
            } catch is StopTransfer {
                item.status = .cancelled
            } catch {
                item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
                errorMessage = "붙여넣기 실패: \(error.localizedDescription)"
            }
            clearCache()
            refresh()
            await e.refreshStorages()
        }
    }

    private func copyOnDevice(_ o: MTPObject, name: String, storage: UInt32, parent: UInt32,
                              entry e: DeviceEntry, item: TransferItem) async throws {
        if item.control.isCancelled { throw MTPError.cancelled }
        if o.isFolder {
            let folder = try await e.device.createFolder(name: name, storage: storage, parent: parent)
            let kids = try await e.device.list(storage: o.storageID, parent: o.handle)
            for k in kids {
                try await copyOnDevice(k, name: k.name, storage: storage, parent: folder.handle, entry: e, item: item)
            }
        } else {
            item.currentFile = o.name
            let h = try await e.device.copy(o.handle, storage: storage, parent: parent)
            if name != o.name, h != 0 { try await e.device.rename(h, to: name) }
            item.baseDone += o.size
            item.done = item.baseDone
            item.filesDone += 1
        }
    }

    private func copyThroughMac(_ o: MTPObject, name: String, from src: DeviceEntry, to e: DeviceEntry,
                                storage: UInt32, parent: UInt32, item: TransferItem) async throws {
        let tmp = FileOps.newTempFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        var urls = try await FileOps.download([o], from: src, into: tmp, item: item, resolver: nil)
        if name != o.name, let u = urls.first {
            let renamed = u.deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.moveItem(at: u, to: renamed)
            urls = [renamed]
        }
        try await FileOps.upload(urls, to: e, storage: storage, parent: parent,
                                 existing: [], item: item, resolver: ConflictResolver())
    }

    /// Finder-style duplicate name: “사진 복사본.jpg”, “사진 복사본 2.jpg”, …
    static func copyName(_ name: String, existing: Set<String>) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        func make(_ n: Int) -> String {
            let stem = n == 1 ? "\(base) 복사본" : "\(base) 복사본 \(n)"
            return ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        var n = 1
        while existing.contains(make(n).lowercased()) { n += 1 }
        return make(n)
    }
}

/// The “퉁” Finder-style sound played when a paste or move onto the phone finishes.
@MainActor
enum PasteSound {
    private static let sound: NSSound? = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Volume Mount.aif",
        byReference: true)

    static func play() {
        if let s = sound {
            s.stop()
            s.play()
        } else {
            NSSound.beep()
        }
    }
}
