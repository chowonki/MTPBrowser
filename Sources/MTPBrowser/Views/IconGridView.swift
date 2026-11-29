import SwiftUI
import AppKit
import MTPKit

struct IconGridView: View {
    @EnvironmentObject var model: BrowserModel
    @State private var anchor: UInt32?
    @State private var dropTargeted = false

    private var cellWidth: CGFloat { max(84, model.iconSize + 40) }

    var body: some View {
        let items = model.displayedItems
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: cellWidth, maximum: cellWidth), spacing: 6)],
                          alignment: .center, spacing: 14) {
                    ForEach(items) { obj in
                        IconCell(object: obj, iconSize: model.iconSize, width: cellWidth,
                                 selected: model.selection.contains(obj.handle))
                            .id(obj.handle)
                            .simultaneousGesture(TapGesture(count: 2).onEnded { model.open(obj) })
                            .simultaneousGesture(TapGesture().onEnded { select(obj, in: items) })
                            .onDrag {
                                if !model.selection.contains(obj.handle) { model.selection = [obj.handle] }
                                return DragDrop.provider(for: obj, model: model)
                            }
                            .contextMenu { ItemContextMenu(object: obj) }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .contentShape(Rectangle())
            .onTapGesture { model.selection = [] }
            .onChange(of: model.selection) { _, sel in
                if sel.count == 1, let h = sel.first { proxy.scrollTo(h) }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3).padding(2)
            }
        }
        .onDrop(of: DragDrop.acceptedTypes, isTargeted: $dropTargeted) { providers in
            DragDrop.handleDrop(providers, into: nil, model: model)
        }
        .contextMenu { BackgroundContextMenu() }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            moveSelection(press.key, items: items)
            return .handled
        }
        .focusable()
        .focusEffectDisabled()
    }

    private func select(_ obj: MTPObject, in items: [MTPObject]) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if model.selection.contains(obj.handle) { model.selection.remove(obj.handle) }
            else { model.selection.insert(obj.handle) }
            anchor = obj.handle
        } else if flags.contains(.shift), let a = anchor,
                  let i = items.firstIndex(where: { $0.handle == a }),
                  let j = items.firstIndex(where: { $0.handle == obj.handle }) {
            model.selection = Set(items[min(i, j)...max(i, j)].map(\.handle))
        } else {
            model.selection = [obj.handle]
            anchor = obj.handle
        }
    }

    private func moveSelection(_ key: KeyEquivalent, items: [MTPObject]) {
        guard !items.isEmpty else { return }
        let perRow = 4 // approximation; good enough for keyboard browsing
        let current = items.firstIndex { model.selection.contains($0.handle) } ?? -1
        var next = current
        switch key {
        case .leftArrow: next = max(0, current - 1)
        case .rightArrow: next = min(items.count - 1, current + 1)
        case .upArrow: next = max(0, current - perRow)
        case .downArrow: next = min(items.count - 1, current < 0 ? 0 : current + perRow)
        default: break
        }
        if next >= 0 { model.selection = [items[next].handle]; anchor = items[next].handle }
    }
}

struct IconCell: View {
    let object: MTPObject
    let iconSize: Double
    let width: CGFloat
    let selected: Bool
    @EnvironmentObject var model: BrowserModel
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 4) {
            FileThumbnail(object: object, size: iconSize)
                .frame(width: iconSize + 12, height: iconSize + 8)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected || targeted ? Color.primary.opacity(0.10) : .clear)
                )
            Text(object.name)
                .font(.system(size: iconSize >= 96 ? 12 : 11))
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(selected ? Color.accentColor : .clear)
                )
                .frame(width: width - 4)
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .help(object.name)
        .onDrop(of: object.isFolder ? DragDrop.acceptedTypes : [], isTargeted: $targeted) { providers in
            guard object.isFolder else { return false }
            return DragDrop.handleDrop(providers, into: object, model: model)
        }
    }
}

/// Icon, or a device-provided thumbnail for photos and videos.
struct FileThumbnail: View {
    let object: MTPObject
    let size: Double
    @EnvironmentObject var model: BrowserModel
    @State private var thumb: NSImage?

    var body: some View {
        Group {
            if let thumb {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
                    .overlay(alignment: .bottomTrailing) {
                        if object.isMovie {
                            Image(systemName: "play.fill")
                                .font(.system(size: max(8, size / 7)))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.black.opacity(0.45), in: Circle())
                                .padding(3)
                        }
                    }
                    .frame(maxWidth: size, maxHeight: size)
            } else {
                Image(nsImage: FileIcons.icon(for: object))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
            }
        }
        .task(id: object.handle) {
            guard object.canHaveThumbnail, size >= 40, let entry = model.entry else { return }
            if let c = ThumbnailCache.shared.cached(device: entry.id, handle: object.handle) { thumb = c; return }
            try? await Task.sleep(for: .milliseconds(120)) // skip cells that scroll past quickly
            guard !Task.isCancelled else { return }
            thumb = await ThumbnailCache.shared.thumbnail(for: object, entry: entry)
        }
    }
}
