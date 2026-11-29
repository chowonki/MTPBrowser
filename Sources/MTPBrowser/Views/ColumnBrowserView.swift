import SwiftUI
import AppKit
import MTPKit

/// Finder "column" (계층) view.
struct ColumnBrowserView: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        if let loc = model.location {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Array(loc.path.enumerated()), id: \.offset) { i, folder in
                            BrowserColumn(index: i, location: loc)
                                .frame(width: 240)
                                .id("col\(i)")
                            Divider()
                        }
                        if let p = model.columnPreview {
                            PreviewPane(object: p)
                                .frame(width: 280)
                                .id("preview")
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
                .onChange(of: loc.path.count) { _, _ in
                    withAnimation(.snappy) { proxy.scrollTo("col\(loc.path.count - 1)", anchor: .trailing) }
                }
                .onChange(of: model.columnPreview) { _, p in
                    if p != nil { withAnimation(.snappy) { proxy.scrollTo("preview", anchor: .trailing) } }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }
}

struct BrowserColumn: View {
    let index: Int
    let location: Location
    @EnvironmentObject var model: BrowserModel
    @State private var dropTargeted = false

    private var isLast: Bool { index == location.path.count - 1 }
    private var key: FolderKey {
        FolderKey(deviceID: location.deviceID, storageID: location.storageID, handle: location.path[index].handle)
    }
    private var items: [MTPObject]? {
        isLast ? (model.isLoading && model.items.isEmpty ? nil : model.displayedItems) : model.children(of: key)
    }

    /// Highlighted row: the next folder in the path, or the file selected in the last column.
    private var highlighted: UInt32? {
        if !isLast { return location.path[index + 1].handle }
        return model.selection.count == 1 ? model.selection.first : nil
    }

    var body: some View {
        Group {
            if let items {
                List(selection: Binding<UInt32?>(get: { highlighted }, set: { pick($0, in: items) })) {
                    ForEach(items) { obj in
                        HStack(spacing: 6) {
                            SmallIcon(object: obj)
                            Text(obj.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 2)
                            if obj.isFolder {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .tag(obj.handle)
                        .onDrag { DragDrop.provider(for: obj, model: model) }
                        .onDrop(of: obj.isFolder ? DragDrop.acceptedTypes : [], isTargeted: nil) { providers in
                            DragDrop.handleDrop(providers, into: obj, model: model)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: UInt32.self) { ids in
                    if let h = ids.first, let obj = items.first(where: { $0.handle == h }) {
                        ItemContextMenu(object: obj)
                    } else {
                        BackgroundContextMenu()
                    }
                } primaryAction: { ids in
                    if let h = ids.first, let obj = items.first(where: { $0.handle == h }), !obj.isFolder {
                        model.open(obj)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { model.loadChildren(key) }
            }
        }
        .overlay {
            if dropTargeted {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .onDrop(of: isLast ? DragDrop.acceptedTypes : [], isTargeted: $dropTargeted) { providers in
            DragDrop.handleDrop(providers, into: nil, model: model)
        }
    }

    private func pick(_ handle: UInt32?, in items: [MTPObject]) {
        guard let handle, let obj = items.first(where: { $0.handle == handle }) else { return }
        let base = location.truncated(to: index)
        if obj.isFolder {
            model.go(to: base.appending(obj))
        } else {
            if !isLast { model.go(to: base) }
            model.selection = [obj.handle]
            model.columnPreview = obj
        }
    }
}

/// Preview column / info panel for a file.
struct PreviewPane: View {
    let object: MTPObject
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                FileThumbnail(object: object, size: 180)
                    .frame(height: 190)
                    .padding(.top, 20)
                VStack(spacing: 3) {
                    Text(object.name)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                    Text("\(object.kindName) — \(Formatters.size(of: object))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("정보").font(.subheadline.weight(.semibold))
                    InfoRow(label: "생성일", value: Formatters.date(object.created))
                    InfoRow(label: "수정일", value: Formatters.date(object.modified))
                    if object.imageWidth > 0 {
                        InfoRow(label: "크기", value: "\(object.imageWidth)×\(object.imageHeight)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button("열기") { model.open(object) }
                    Button("다운로드") { model.download([object]) }
                }
                .controlSize(.regular)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 20)
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.caption)
    }
}
