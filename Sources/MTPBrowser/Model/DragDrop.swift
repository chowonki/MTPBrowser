import AppKit
import SwiftUI
import UniformTypeIdentifiers
import MTPKit

extension UTType {
    static let mtpObject = UTType(exportedAs: "com.chowonki.mtpbrowser.object")
}

struct DragPayload: Codable, Hashable {
    var deviceID: String
    var storageID: UInt32
    var handle: UInt32
    var name: String
    var isFolder: Bool
    var size: UInt64
}

@MainActor
enum DragDrop {
    /// Item provider for dragging an object out of the browser.
    /// Inside the app it carries a `DragPayload` (move); to Finder it is a lazily downloaded file.
    static func provider(for obj: MTPObject, model: BrowserModel) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let payload = model.dragPayload(for: obj), let entry = model.entry else { return provider }
        provider.suggestedName = obj.name

        if let data = try? JSONEncoder().encode(payload) {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.mtpObject.identifier,
                                                visibility: .ownProcess) { completion in
                completion(data, nil)
                return nil
            }
        }

        let typeID = obj.isFolder ? UTType.folder.identifier : obj.utType.identifier
        provider.registerFileRepresentation(forTypeIdentifier: typeID, fileOptions: [], visibility: .all) { completion in
            let progress = Progress(totalUnitCount: Int64(clamping: obj.size))
            Task { @MainActor in
                let folder = FileOps.newTempFolder()
                let item = TransferItem(kind: .download, title: obj.name)
                TransferManager.shared.add(item)
                do {
                    let (bytes, files) = try await FileOps.measure([obj], entry: entry)
                    item.total = bytes; item.filesTotal = files
                    let urls = try await FileOps.download([obj], from: entry, into: folder, item: item, resolver: nil)
                    item.status = .finished
                    item.done = item.total
                    progress.completedUnitCount = progress.totalUnitCount
                    completion(urls.first, false, nil)
                } catch {
                    item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
                    completion(nil, false, error)
                }
            }
            return progress
        }
        return provider
    }

    static let acceptedTypes: [UTType] = [.mtpObject, .fileURL]

    /// Handles a drop onto `folder` (nil = current folder).
    static func handleDrop(_ providers: [NSItemProvider], into folder: MTPObject?, model: BrowserModel) -> Bool {
        let internal = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.mtpObject.identifier) }
        if !internal.isEmpty {
            Task { @MainActor in
                var payloads: [DragPayload] = []
                for p in internal {
                    if let data = await loadData(p, type: UTType.mtpObject.identifier),
                       let d = try? JSONDecoder().decode(DragPayload.self, from: data) { payloads.append(d) }
                }
                model.move(payloads, into: folder)
            }
            return true
        }
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for p in files {
                if let u = await loadURL(p) { urls.append(u) }
            }
            model.upload(urls, into: folder)
        }
        return true
    }

    private static func loadData(_ p: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { cont in
            p.loadDataRepresentation(forTypeIdentifier: type) { data, _ in cont.resume(returning: data) }
        }
    }

    private static func loadURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
        }
    }
}
