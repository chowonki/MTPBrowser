import SwiftUI
import QuickLook
import AppKit
import MTPKit

/// One browser window, laid out like the macOS 27 Finder:
/// floating sidebar · glass toolbar groups over the content · minimised search · optional path/status bars.
struct ContentView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var transfers: TransferManager

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 300)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            DetailView()
                .navigationTitle(model.title)
                .toolbar { BrowserToolbar() }
        }
        .modifier(BrowserAlerts())
        .sheet(item: $model.infoTarget) { obj in
            InfoSheet(object: obj)
        }
        .quickLookPreview($model.quickLookURL)
    }
}

// MARK: - Toolbar

/// Finder 27 order: ‹ › · title · view popup · group menu · [download | upload | …] · device · search.
struct BrowserToolbar: ToolbarContent {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var transfers: TransferManager

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { model.goBack() } label: { Label("뒤로", systemImage: "chevron.left") }
                .disabled(!model.canGoBack)
                .help("뒤로")
            Button { model.goForward() } label: { Label("앞으로", systemImage: "chevron.right") }
                .disabled(!model.canGoForward)
                .help("앞으로")
        }

        ToolbarItem(placement: .primaryAction) {
            ViewModePicker()
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            SortMenu()
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.download(model.selectedItems) } label: {
                Label("Mac으로 받기", systemImage: "square.and.arrow.down")
            }
            .help("선택한 항목을 Mac으로 받기")
            .disabled(model.selection.isEmpty)

            Button { model.uploadWithPanel() } label: {
                Label("Mac에서 올리기", systemImage: "square.and.arrow.up")
            }
            .help("Mac의 파일을 이 폴더에 올리기")
            .disabled(model.location == nil)

            Menu {
                ActionMenuItems()
            } label: {
                Label("동작", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .help("선택한 항목으로 작업 수행")
            .disabled(model.location == nil)
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            DeviceMenu()
        }

        if !transfers.items.isEmpty {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                TransfersToolbarButton()
            }
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            ToolbarSearch()
        }
    }
}

/// Finder's search: a round magnifying-glass button that opens into a native search field (⌘F too).
/// The field gets the text cursor right away and folds back to the button when editing ends while
/// it is empty (click elsewhere, Tab) or on Esc.
struct ToolbarSearch: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        if model.searchExpanded || !model.searchText.isEmpty {
            ToolbarSearchField(text: $model.searchText) {
                withAnimation(.snappy(duration: 0.2)) { model.searchExpanded = false }
            }
            .frame(width: 190)
        } else {
            Button { withAnimation(.snappy(duration: 0.2)) { model.searchExpanded = true } } label: {
                Label("검색", systemImage: "magnifyingglass")
            }
            .help("검색")
        }
    }
}

private struct ToolbarSearchField: NSViewRepresentable {
    @Binding var text: String
    var collapse: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let f = AutoFocusSearchField()
        f.placeholderString = "검색"
        f.stringValue = text
        f.delegate = context.coordinator
        f.sendsSearchStringImmediately = true
        f.focusRingType = .none
        return f
    }

    func updateNSView(_ f: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if f.stringValue != text { f.stringValue = text }
    }

    final class AutoFocusSearchField: NSSearchField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                w.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ToolbarSearchField
        init(_ p: ToolbarSearchField) { parent = p }

        func controlTextDidChange(_ note: Notification) {
            guard let f = note.object as? NSSearchField else { return }
            parent.text = f.stringValue
        }

        func controlTextDidEndEditing(_ note: Notification) {
            guard let f = note.object as? NSSearchField else { return }
            parent.text = f.stringValue
            if f.stringValue.isEmpty { parent.collapse() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.cancelOperation(_:)) {
                parent.text = ""
                parent.collapse()
                control.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }
    }
}

/// Finder's “보기” control: a pop-up button showing the current view's icon with ⌃⌄ arrows;
/// clicking it pops a text-only menu (아이콘 / 목록 / 계층 / 갤러리) over the button, current item aligned.
struct ViewModePicker: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        ViewModePopUp(mode: $model.viewMode)
            .help("항목 보기 방식 변경")
    }
}

private struct ViewModePopUp: NSViewRepresentable {
    @Binding var mode: ViewMode

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.bezelStyle = .toolbar
        b.isBordered = true
        b.imagePosition = .imageOnly
        b.setAccessibilityLabel("보기")
        for m in ViewMode.allCases {
            b.addItem(withTitle: m.title)
            b.lastItem?.representedObject = m.rawValue
        }
        b.target = context.coordinator
        b.action = #selector(Coordinator.changed(_:))
        if let cell = b.cell as? NSPopUpButtonCell {
            cell.usesItemFromMenu = false
            cell.arrowPosition = .arrowAtBottom
        }
        apply(to: b)
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        apply(to: b)
    }

    private func apply(to b: NSPopUpButton) {
        if let i = ViewMode.allCases.firstIndex(of: mode), b.indexOfSelectedItem != i { b.selectItem(at: i) }
        let shown = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        shown.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: mode.title)
        (b.cell as? NSPopUpButtonCell)?.menuItem = shown
    }

    final class Coordinator: NSObject {
        var parent: ViewModePopUp
        init(_ p: ViewModePopUp) { parent = p }
        @objc func changed(_ sender: NSPopUpButton) {
            guard let raw = sender.selectedItem?.representedObject as? String,
                  let m = ViewMode(rawValue: raw) else { return }
            parent.mode = m
        }
    }
}

/// Finder's “그룹” pull-down, used here for sorting.
struct SortMenu: View {
    @EnvironmentObject var model: BrowserModel

    enum SortKey: Hashable { case name, date, size, kind }

    var body: some View {
        Menu {
            Picker("정렬 기준", selection: sortKey) {
                Text("이름").tag(SortKey.name)
                Text("수정일").tag(SortKey.date)
                Text("크기").tag(SortKey.size)
                Text("종류").tag(SortKey.kind)
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("폴더를 위에 표시", isOn: $model.foldersFirst)
            Toggle("숨김 파일 보기", isOn: $model.showHidden)
        } label: {
            Label("정렬", systemImage: "square.grid.3x1.below.line.grid.1x2")
        }
        .help("항목 정렬 방식 변경")
    }

    private var sortKey: Binding<SortKey> {
        Binding {
            guard let kp = model.sortOrder.first?.keyPath else { return .name }
            if kp == \MTPObject.sortDate as PartialKeyPath<MTPObject> { return .date }
            if kp == \MTPObject.sortSize as PartialKeyPath<MTPObject> { return .size }
            if kp == \MTPObject.kindName as PartialKeyPath<MTPObject> { return .kind }
            return .name
        } set: { key in
            switch key {
            case .name: model.sortOrder = [KeyPathComparator(\MTPObject.name, comparator: .localizedStandard)]
            case .date: model.sortOrder = [KeyPathComparator(\MTPObject.sortDate, order: .reverse)]
            case .size: model.sortOrder = [KeyPathComparator(\MTPObject.sortSize, order: .reverse)]
            case .kind: model.sortOrder = [KeyPathComparator(\MTPObject.kindName, comparator: .localizedStandard)]
            }
        }
    }
}

/// Device pull-down (sits where Finder shows extension items): Finder drive, reconnect, eject.
struct DeviceMenu: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        if let entry = model.entry {
            DeviceMenuContent(entry: entry)
        } else {
            Button { devices.scan() } label: {
                Label("기기 다시 검색", systemImage: "cable.connector")
            }
            .help("연결된 기기 다시 검색")
        }
    }
}

private struct DeviceMenuContent: View {
    @ObservedObject var entry: DeviceEntry
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        Menu {
            if let p = entry.mountPath {
                Button("Finder에서 열기") { FinderMount.reveal(p) }
            } else {
                Button("Finder에 드라이브로 연결") {
                    Task { await entry.mountInFinder(); if let p = entry.mountPath { FinderMount.reveal(p) } }
                }
            }
            Divider()
            Button("다시 연결") { devices.retry(entry) }
            Button("연결 해제") { devices.eject(entry) }
            if let info = entry.info {
                Divider()
                Text("\(info.manufacturer) \(info.model)")
                if !info.deviceVersion.isEmpty { Text("버전 \(info.deviceVersion)") }
            }
        } label: {
            Label(entry.name, systemImage: entry.symbolName)
        }
        .help("“\(entry.name)”")
    }
}

struct TransfersToolbarButton: View {
    @EnvironmentObject var transfers: TransferManager
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Label { Text("전송") } icon: { TransfersToolbarIcon() }
        }
        .help("전송")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            TransfersView().environmentObject(transfers)
        }
        .onChange(of: transfers.active.count) { old, new in
            if new > old { shown = true }
        }
    }
}

/// Items shared by the toolbar action menu and the background context menu.
struct ActionMenuItems: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        let sel = model.selectedItems
        Button("새로운 폴더") { model.beginNewFolder() }
        Button("Mac에서 올리기…") { model.uploadWithPanel() }
        if !sel.isEmpty {
            Divider()
            Button("열기") { model.openSelection() }
            Button("다운로드 폴더로 받기") { model.download(sel) }
            Button("다른 위치로 다운로드…") { model.downloadWithPanel(sel) }
            Divider()
            if sel.count == 1 {
                Button("정보 가져오기") { model.infoTarget = sel.first }
                Button("이름 변경") { model.beginRename() }
                Button("경로 복사") { model.copyPath(sel[0]) }
            }
            Button("삭제…", role: .destructive) { model.requestDelete() }
        }
        Divider()
        Button("새로고침") { model.refresh() }
    }
}

// MARK: - Content

struct DetailView: View {
    @EnvironmentObject var model: BrowserModel
    @AppStorage("showPathBar") private var showPathBar = false
    @AppStorage("showStatusBar") private var showStatusBar = false

    var body: some View {
        Group {
            if model.location == nil {
                EmptyStateView()
            } else {
                VStack(spacing: 0) {
                    ZStack(alignment: .top) {
                        content
                        if let err = model.errorMessage {
                            ErrorBanner(message: err) { model.errorMessage = nil }
                                .padding(10)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showPathBar || showStatusBar {
                        VStack(spacing: 0) {
                            Divider()
                            if showPathBar { PathBar() }
                            if showPathBar && showStatusBar { Divider() }
                            if showStatusBar { StatusBar() }
                        }
                        .background(Color(nsColor: .textBackgroundColor))
                    }
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: model.errorMessage)
        .onKeyPress(.space) {
            model.quickLook()
            return .handled
        }
        .onKeyPress(.return) {
            guard model.selection.count == 1 else { return .ignored }
            model.beginRename()
            return .handled
        }
        .onDeleteCommand { model.requestDelete() }
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            switch model.viewMode {
            case .icons: IconGridView()
            case .list: ListTableView()
            case .columns: ColumnBrowserView()
            case .gallery: GalleryView()
            }
            if model.isLoading && model.items.isEmpty {
                ProgressView().controlSize(.regular)
            } else if !model.isLoading && model.displayedItems.isEmpty && model.viewMode != .columns && model.viewMode != .gallery {
                Text(model.searchText.isEmpty ? "폴더가 비어 있음" : "검색 결과 없음")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(message).font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: 560)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Rename / new folder / delete alerts.
struct BrowserAlerts: ViewModifier {
    @EnvironmentObject var model: BrowserModel

    func body(content: Content) -> some View {
        content
            .alert("이름 변경", isPresented: Binding(get: { model.renameTarget != nil },
                                                set: { if !$0 { model.renameTarget = nil } })) {
                TextField("이름", text: $model.renameText)
                Button("이름 변경") { model.commitRename() }
                    .keyboardShortcut(.defaultAction)
                Button("취소", role: .cancel) { model.renameTarget = nil }
            } message: {
                Text("새로운 이름을 입력하세요.")
            }
            .alert("새로운 폴더", isPresented: $model.showNewFolder) {
                TextField("폴더 이름", text: $model.newFolderName)
                Button("생성") { model.createFolder() }
                    .keyboardShortcut(.defaultAction)
                Button("취소", role: .cancel) {}
            } message: {
                Text("“\(model.title)”에 만들 폴더 이름을 입력하세요.")
            }
            .alert(deleteTitle, isPresented: Binding(get: { !model.deleteCandidates.isEmpty },
                                                    set: { if !$0 { model.deleteCandidates = [] } })) {
                Button("삭제", role: .destructive) { model.performDelete() }
                Button("취소", role: .cancel) { model.deleteCandidates = [] }
            } message: {
                Text("기기에서 바로 삭제되며 실행 취소할 수 없습니다.")
            }
    }

    private var deleteTitle: String {
        let c = model.deleteCandidates
        if c.count == 1 { return "“\(c[0].name)”을(를) 영구적으로 삭제하겠습니까?" }
        return "\(c.count)개 항목을 영구적으로 삭제하겠습니까?"
    }
}
