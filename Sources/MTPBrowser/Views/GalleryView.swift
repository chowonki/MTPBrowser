import SwiftUI
import AppKit
import MTPKit

/// Finder's gallery view: a large preview of the selected item with its name and details,
/// and a strip of thumbnails along the bottom (← → to move, double-click / ⌘↓ to open).
struct GalleryView: View {
    @EnvironmentObject var model: BrowserModel

    private var items: [MTPObject] { model.displayedItems }
    private var current: MTPObject? {
        items.first { model.selection.contains($0.handle) } ?? items.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if let obj = current {
                GalleryPreview(object: obj)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.open(obj) }
                    .contextMenu { ItemContextMenu(object: obj) }
            } else {
                Spacer()
            }
            strip
        }
        .background(Color(nsColor: .textBackgroundColor))
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onAppear {
            if model.selection.isEmpty, let f = items.first { model.selection = [f.handle] }
        }
        .mtpDropTarget(isTargeted: nil) { urls in DragDrop.handleDrop(urls, into: nil, model: model) }
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(items) { obj in
                        let selected = model.selection.contains(obj.handle)
                        FileThumbnail(object: obj, size: 52)
                            .frame(width: 60, height: 60)
                            .padding(4)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? Color.primary.opacity(0.12) : .clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
                            )
                            .id(obj.handle)
                            .help(obj.name)
                            .onTapGesture(count: 2) { model.open(obj) }
                            .simultaneousGesture(TapGesture().onEnded { model.selection = [obj.handle] })
                            .onDrag {
                                model.selection = [obj.handle]
                                return DragDrop.provider(for: obj, model: model)
                            }
                            .contextMenu { ItemContextMenu(object: obj) }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .frame(height: 92)
            .onChange(of: model.selection) { _, sel in
                if let h = sel.first { withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(h, anchor: .center) } }
            }
        }
    }

    private func step(_ d: Int) {
        guard !items.isEmpty else { return }
        let i = current.flatMap { c in items.firstIndex { $0.handle == c.handle } } ?? 0
        let n = min(max(i + d, 0), items.count - 1)
        model.selection = [items[n].handle]
    }
}

private struct GalleryPreview: View {
    let object: MTPObject
    @EnvironmentObject var model: BrowserModel
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 14) {
            GeometryReader { geo in
                let side = max(64, min(geo.size.width, geo.size.height))
                Group {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        FileThumbnail(object: object, size: object.canHaveThumbnail ? side : min(side, 256))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .padding(.horizontal, 30)
            .padding(.top, 24)

            VStack(spacing: 3) {
                Text(object.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 8)
        }
        .task(id: object.handle) {
            image = nil
            guard object.isImage else { return }
            try? await Task.sleep(for: .milliseconds(250)) // don't fetch while flicking through
            guard !Task.isCancelled else { return }
            image = await model.previewImage(object)
        }
    }

    private var details: String {
        var parts = [object.kindName]
        if !object.isFolder { parts.append(Formatters.size(of: object)) }
        if object.imageWidth > 0 { parts.append("\(object.imageWidth)×\(object.imageHeight)") }
        parts.append(Formatters.date(object.modified))
        return parts.joined(separator: " · ")
    }
}
