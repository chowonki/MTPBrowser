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

    /// Item provider for dragging an object out of the browser: to Finder it is a lazily
    /// downloaded file; dropped back inside the app it becomes a move.
    static func provider(for obj: MTPObject, model: BrowserModel) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let payload = model.dragPayload(for: obj), let entry = model.entry else { return provider }
        provider.suggestedName = obj.name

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

    /// Everything a drop target accepts: Finder files plus our own lazily-provided items.
    static let acceptedTypes: [UTType] = [.fileURL, .data, .folder]

    /// Handles a drop onto `folder` (nil = current folder).
    /// Anything that yields a real file URL is uploaded; only when nothing does, and one of our
    /// own drags is in flight, is it treated as a move inside the device.
    static func handleDrop(_ providers: [NSItemProvider], into folder: MTPObject?, model: BrowserModel) -> Bool {
        guard !providers.isEmpty else { return false }
        let drag = activeDrag
        MTPLog.log("drop: \(providers.count) item(s), types \(providers.map(\.registeredTypeIdentifiers))")
        Task { @MainActor in
            var urls: [URL] = []
            for p in providers {
                if let u = await loadFileURL(p) { urls.append(u) }
            }
            // A file URL pointing into our own temp folder is our drag-out coming back: treat as in-app.
            let tempRoot = FileOps.tempRoot.standardizedFileURL.path
            let external = urls.filter { !$0.path.hasPrefix(tempRoot) }
            if !external.isEmpty {
                activeDrag = nil
                MTPLog.log("drop: upload \(external.map(\.path))")
                model.upload(external, into: folder)
                return
            }
            guard let drag, Date().timeIntervalSince(drag.started) < 600 else {
                MTPLog.log("drop: nothing usable")
                return
            }
            activeDrag = nil
            let names = Set(providers.compactMap(\.suggestedName))
            let recent = Date().timeIntervalSince(drag.started) < 60
            let payloads = drag.payloads.values.filter { names.contains($0.name) || (names.isEmpty && recent) }
            MTPLog.log("drop: in-app move of \(payloads.map(\.name))")
            if !payloads.isEmpty { model.move(Array(payloads), into: folder) }
        }
        return true
    }

    /// Reads the dropped file URL and resolves Finder's file-reference form
    /// (file:///.file/id=…) into a real path, so names and contents are read correctly.
    private static func loadFileURL(_ p: NSItemProvider) async -> URL? {
        var raw: URL?
        for type in [UTType.fileURL.identifier, UTType.url.identifier] where raw == nil {
            guard p.hasItemConformingToTypeIdentifier(type) else { continue }
            raw = await withCheckedContinuation { cont in
                p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    cont.resume(returning: data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                }
            }
        }
        if raw == nil, p.canLoadObject(ofClass: URL.self) {
            raw = await withCheckedContinuation { cont in
                _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
            }
        }
        // Fallback: whatever type SwiftUI handed us, try to read a file path/URL out of it.
        if raw == nil {
            for type in p.registeredTypeIdentifiers where raw == nil {
                let data: Data? = await withCheckedContinuation { cont in
                    p.loadDataRepresentation(forTypeIdentifier: type) { d, _ in cont.resume(returning: d) }
                }
                guard let data else { continue }
                if let u = URL(dataRepresentation: data, relativeTo: nil), u.isFileURL { raw = u; break }
                if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) {
                    if let paths = plist as? [String], let f = paths.first { raw = URL(fileURLWithPath: f); break }
                    if let str = plist as? String, let u = URL(string: str), u.isFileURL { raw = u; break }
                }
                if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)) {
                    if let u = URL(string: str), u.isFileURL { raw = u; break }
                    if str.hasPrefix("/") { raw = URL(fileURLWithPath: str); break }
                }
                MTPLog.log("drop: type \(type) gave \(data.count) bytes: \(data.prefix(48).map { String(format: "%02x", $0) }.joined())")
            }
        }
        guard let raw, raw.isFileURL else { return nil }
        let resolved = (raw as NSURL).filePathURL ?? raw
        return resolved.standardizedFileURL
    }
}
