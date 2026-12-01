import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MTPKit

struct DragPayload: Codable, Hashable {
    var deviceID: String
    var storageID: UInt32
    var handle: UInt32
    var parent: UInt32
    var name: String
    var isFolder: Bool
    var size: UInt64
}

@MainActor
enum DragDrop {
    /// Objects currently being dragged out of a browser window. Kept in-process (instead of
    /// on the pasteboard) so Finder only ever sees the real file promise.
    private static var activeDrag: (payloads: [UInt32: DragPayload], started: Date)?

    /// Handles of an in-app drag that started within the last `maxAge` seconds (and clears it).
    /// Used to move icons inside the icon view without fetching the files.
    static func takeRecentDrag(maxAge: TimeInterval = 120) -> Set<UInt32>? {
        guard let a = activeDrag, Date().timeIntervalSince(a.started) < maxAge else { return nil }
        activeDrag = nil
        return Set(a.payloads.keys)
    }

    /// Item provider for dragging an object out of the browser: to Finder it is a lazily
    /// downloaded file; dropped back inside the app it becomes a move.
    static func provider(for obj: MTPObject, model: BrowserModel) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let payload = model.dragPayload(for: obj), let entry = model.entry else { return provider }
        // Finder appends the type's extension to the suggested name, so leave it off when it would repeat.
        let ext = (obj.name as NSString).pathExtension
        if !obj.isFolder, !ext.isEmpty,
           obj.utType.preferredFilenameExtension?.lowercased() == ext.lowercased() {
            provider.suggestedName = (obj.name as NSString).deletingPathExtension
        } else {
            provider.suggestedName = obj.name
        }

        // Remember everything that is part of this drag (the whole selection when dragging a selected item).
        var map = [obj.handle: payload]
        if model.selection.contains(obj.handle) {
            for o in model.selectedItems { if let p = model.dragPayload(for: o) { map[o.handle] = p } }
        }
        if let a = activeDrag, Date().timeIntervalSince(a.started) < 1 {
            map.merge(a.payloads) { a, _ in a }
        }
        activeDrag = (map, Date())

        let typeID = obj.isFolder ? UTType.folder.identifier : obj.utType.identifier
        provider.registerFileRepresentation(forTypeIdentifier: typeID, fileOptions: [], visibility: .all) { completion in
            let progress = Progress(totalUnitCount: Int64(clamping: max(obj.size, 1)))
            Task { @MainActor in
                MTPLog.log("drag-out: providing \(obj.name) (\(obj.size) bytes)")
                let folder = FileOps.newTempFolder()
                let item = TransferItem(kind: .download, title: obj.name)
                item.subject = obj.name
                TransferManager.shared.add(item)
                do {
                    let (bytes, files) = try await FileOps.measure([obj], entry: entry)
                    item.total = bytes; item.filesTotal = files
                    let urls = try await FileOps.download([obj], from: entry, into: folder, item: item, resolver: nil)
                    item.status = .finished
                    item.done = item.total
                    item.localURL = urls.first
                    progress.completedUnitCount = progress.totalUnitCount
                    if let u = urls.first {
                        let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
                        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                        MTPLog.log("drag-out: ready \(u.path) (\(size) bytes)")
                    }
                    completion(urls.first, false, nil)
                } catch {
                    MTPLog.log("drag-out: failed \(error)")
                    item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
                    completion(nil, false, error)
                }
            }
            return progress
        }
        return provider
    }

    /// Handles dropped file URLs onto `folder` (nil = current folder).
    /// URLs from our own temp folder are our drag coming back → move on the device; the rest are uploaded.
    static func handleDrop(_ urls: [URL], into folder: MTPObject?, model: BrowserModel) -> Bool {
        guard !urls.isEmpty else { return false }
        let files = urls.map { ((($0 as NSURL).filePathURL) ?? $0).standardizedFileURL }
        let tempRoot = FileOps.tempRoot.resolvingSymlinksInPath().path
        let isOurs: (URL) -> Bool = { $0.resolvingSymlinksInPath().path.hasPrefix(tempRoot) }
        let external = files.filter { !isOurs($0) }
        let ours = files.filter(isOurs)
        MTPLog.log("drop: external \(external.map(\.path)) ours \(ours.map(\.lastPathComponent))")

        if !ours.isEmpty, let drag = activeDrag {
            let names = Set(ours.map(\.lastPathComponent))
            let payloads = drag.payloads.values.filter { names.contains($0.name) }
            activeDrag = nil
            if !payloads.isEmpty { model.move(Array(payloads), into: folder) }
        }
        if !external.isEmpty {
            activeDrag = nil
            model.upload(external, into: folder)
        }
        return true
    }
}

extension View {
    /// Drop target for files from Finder (and our own drags), using the URL-based drop API
    /// so the app always gets the real file location rather than its contents.
    @ViewBuilder
    func mtpDropTarget(enabled: Bool = true, isTargeted: Binding<Bool>? = nil,
                       perform: @escaping ([URL]) -> Bool) -> some View {
        if enabled {
            self.dropDestination(for: URL.self) { urls, _ in
                perform(urls)
            } isTargeted: { t in
                isTargeted?.wrappedValue = t
            }
        } else {
            self
        }
    }
}
