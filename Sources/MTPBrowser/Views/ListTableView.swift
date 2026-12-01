import SwiftUI
import AppKit
import MTPKit

struct ListTableView: View {
    @EnvironmentObject var model: BrowserModel
    @State private var dropTargeted = false

    var body: some View {
        Table(of: MTPObject.self, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("이름", value: \.name, comparator: .localizedStandard) { obj in
                HStack(spacing: 6) {
                    SmallIcon(object: obj)
                    Text(obj.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(obj.name)
            }
            .width(min: 180, ideal: 340)

            TableColumn("수정일", value: \.sortDate) { obj in
                Text(Formatters.date(obj.modified)).foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 180)

            TableColumn("크기", value: \.sortSize) { obj in
                Text(Formatters.size(of: obj))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 84)

            TableColumn("종류", value: \.kindName, comparator: .localizedStandard) { obj in
                Text(obj.kindName).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 150)
        } rows: {
            ForEach(model.displayedItems) { obj in
                TableRow(obj)
                    .itemProvider { DragDrop.provider(for: obj, model: model) }
            }
        }
        .contextMenu(forSelectionType: UInt32.self) { ids in
            if ids.isEmpty {
                BackgroundContextMenu()
            } else if let obj = target(ids) {
                ItemContextMenu(object: obj)
            }
        } primaryAction: { ids in
            let objs = model.items.filter { ids.contains($0.handle) }
            if objs.count == 1 { model.open(objs[0]) }
            else { for o in objs where !o.isFolder { model.open(o) } }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 3).padding(2)
                    .allowsHitTesting(false)
            }
        }
        .mtpDropTarget(isTargeted: $dropTargeted) { urls in
            DragDrop.handleDrop(urls, into: nil, model: model)
        }
    }

    private func target(_ ids: Set<UInt32>) -> MTPObject? {
        // With several ids they are the selection; ItemContextMenu then acts on the whole selection.
        return model.items.first { ids.contains($0.handle) }
    }
}

struct SmallIcon: View {
    let object: MTPObject
    var size: CGFloat = 16

    var body: some View {
        Image(nsImage: FileIcons.icon(for: object))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
    }
}

/// Context menu for one item (acts on the whole selection when the item is part of it).
struct ItemContextMenu: View {
    let object: MTPObject
    @EnvironmentObject var model: BrowserModel

    private var targets: [MTPObject] {
        model.selection.contains(object.handle) && model.selection.count > 1 ? model.selectedItems : [object]
    }

    var body: some View {
        let t = targets
        Button("열기") {
            if t.count == 1 { model.open(t[0]) } else { for o in t where !o.isFolder { model.open(o) } }
        }
        if t.count == 1 && object.isFolder {
            Button("새로운 탭에서 열기") { BrowserRegistry.shared.openInNewTab(object, from: model) }
        }
        if t.count == 1 && !object.isFolder {
            Button("훑어보기") {
                model.selection = [object.handle]
                model.quickLook()
            }
        }
        Divider()
        Button(t.count == 1 ? "“\(object.name)” 복사하기" : "\(t.count)개 항목 복사하기") { model.copyItems(t) }
        Divider()
        Button(t.count == 1 ? "다운로드 폴더로 받기" : "\(t.count)개 항목을 다운로드 폴더로 받기") { model.download(t) }
        Button("다른 위치로 다운로드…") { model.downloadWithPanel(t) }
        if object.isFolder && t.count == 1 {
            Button("이 폴더에 올리기…") { uploadInto(object) }
        }
        Divider()
        if t.count == 1 {
            Button("정보 가져오기") { model.infoTarget = object }
            Button("이름 변경") { model.beginRename(object) }
            Button("경로 복사") { model.copyPath(object) }
        }
        if object.isFolder && t.count == 1 {
            Button("사이드바에 추가") { model.addFavorite(object) }
        }
        Divider()
        Button("삭제…", role: .destructive) { model.requestDelete(t) }
    }

    private func uploadInto(_ folder: MTPObject) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "업로드"
        panel.message = "“\(folder.name)”에 올릴 항목을 선택하세요"
        if panel.runModal() == .OK { model.upload(panel.urls, into: folder) }
    }
}

struct BackgroundContextMenu: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        Button("새로운 폴더") { model.beginNewFolder() }
        Button("Mac에서 올리기…") { model.uploadWithPanel() }
        if model.canPaste {
            Divider()
            Button("항목 붙여넣기") { model.paste() }
            if MTPClipboard.shared.isCurrent, MTPClipboard.shared.deviceID == model.location?.deviceID {
                Button("여기로 항목 이동") { model.moveCopiedHere() }
            }
        }
        Divider()
        Menu("보기") {
            ForEach(ViewMode.allCases) { m in
                Button(m.title) { model.viewMode = m }
            }
        }
        Toggle("숨김 파일 보기", isOn: $model.showHidden)
        if model.viewMode == .icons {
            Divider()
            IconArrangeMenuItems(model: model)
        }
        if !(model.location?.isRoot ?? true) {
            Button("현재 폴더를 사이드바에 추가") { model.addFavorite() }
        }
        Divider()
        Button("새로고침") { model.refresh() }
    }
}


/// Finder's icon-view arrangement commands (보기 메뉴 and the icon view's background menu).
struct IconArrangeMenuItems: View {
    @ObservedObject var model: BrowserModel

    var body: some View {
        Button("아이콘 정리") { model.cleanUpIcons() }
            .disabled(model.viewMode != .icons)
        Button("선택 항목 정리") { model.cleanUpIcons(selectedOnly: true) }
            .disabled(model.viewMode != .icons || model.selection.isEmpty)
        Menu("아이콘 정리 방식") {
            ForEach(IconArrangement.keys) { k in
                Button(k.title) { model.cleanUpIcons(by: k) }
            }
        }
        .disabled(model.viewMode != .icons)
        Picker("다음으로 정렬", selection: $model.iconArrangement) {
            ForEach([IconArrangement.none, .grid]) { a in Text(a.title).tag(a) }
            Divider()
            ForEach(IconArrangement.keys) { a in Text(a.title).tag(a) }
        }
        .pickerStyle(.menu)
        .disabled(model.viewMode != .icons)
    }
}
