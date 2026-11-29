import SwiftUI
import QuickLook
import AppKit
import MTPKit

struct ContentView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager
    @EnvironmentObject var transfers: TransferManager
    @State private var showTransfers = false

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 320)
        } detail: {
            // Toolbar lives on the detail column so back/forward sit at the start of the
            // content area, like Finder, instead of on the sidebar edge.
            DetailView()
                .navigationTitle(model.title)
                .toolbar { toolbarContent }
        }
        .modifier(BrowserAlerts())
        .sheet(item: $model.infoTarget) { obj in
            InfoSheet(object: obj)
        }
        .quickLookPreview($model.quickLookURL)
        .onChange(of: transfers.active.count) { old, new in
            if new > old { showTransfers = true }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ControlGroup {
                Button { model.goBack() } label: { Label("뒤로", systemImage: "chevron.left") }
                    .disabled(!model.canGoBack)
                    .help("뒤로")
                Button { model.goForward() } label: { Label("앞으로", systemImage: "chevron.right") }
                    .disabled(!model.canGoForward)
                    .help("앞으로")
            }
            .controlGroupStyle(.navigation)
        }

        ToolbarItem(placement: .primaryAction) {
            // Finder-style: one button showing the current view, with a dropdown.
            Menu {
                Picker("보기", selection: $model.viewMode) {
                    ForEach(ViewMode.allCases) { m in
                        Label(m.title, systemImage: m.symbol).tag(m)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label(model.viewMode.title, systemImage: model.viewMode.symbol)
            }
            .help("항목 보기 방식 변경")
        }

        ToolbarItem(placement: .primaryAction) {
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

        ToolbarItem(placement: .primaryAction) {
            Menu {
                ActionMenuItems()
            } label: {
                Label("작업", systemImage: "ellipsis.circle")
            }
            .help("선택한 항목으로 작업 수행")
            .disabled(model.location == nil)
        }

        ToolbarItem(placement: .primaryAction) {
            if let e = model.entry { FinderToolbarButton(entry: e) }
        }

        ToolbarItem(placement: .primaryAction) {
            Button { showTransfers.toggle() } label: {
                TransfersToolbarIcon()
            }
            .help("전송")
            .popover(isPresented: $showTransfers, arrowEdge: .bottom) {
                TransfersView()
                    .environmentObject(transfers)
            }
        }

        ToolbarItem(placement: .primaryAction) {
            ExpandingSearchField()
        }
    }

    enum SortKey: Hashable { case name, date, size, kind }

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
            }
            Button("삭제…", role: .destructive) { model.requestDelete() }
        }
        Divider()
        Button("새로고침") { model.refresh() }
    }
}

struct DetailView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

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
                    Divider()
                    PathBar()
                    StatusBar()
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
            }
            if model.isLoading && model.items.isEmpty {
                ProgressView().controlSize(.regular)
            } else if !model.isLoading && model.displayedItems.isEmpty && model.viewMode != .columns {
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
    }
}

/// Rename / new folder / delete / error alerts.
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

/// Opens (or mounts) the device in Finder.
struct FinderToolbarButton: View {
    @ObservedObject var entry: DeviceEntry

    var body: some View {
        Button {
            if let p = entry.mountPath { FinderMount.reveal(p) }
            else { Task { await entry.mountInFinder(); if let p = entry.mountPath { FinderMount.reveal(p) } } }
        } label: {
            Label("Finder에서 열기", systemImage: "externaldrive.connected.to.line.below")
        }
        .help(entry.mountPath == nil ? "Finder에 드라이브로 연결" : "Finder에서 열기")
    }
}

/// Finder-style search: a magnifying-glass button that expands into a field when clicked
/// (⌘F too) and collapses again when it is empty and loses focus or Esc is pressed.
struct ExpandingSearchField: View {
    @EnvironmentObject var model: BrowserModel
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if model.searchExpanded || !model.searchText.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("검색", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .frame(width: 170)
                        .onExitCommand { collapse(clear: true) }
                    // Always shown while expanded: clears the search and folds the field back to the icon.
                    Button { collapse(clear: true) } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("검색 닫기")
                }
                .padding(.horizontal, 8)
                .onAppear { focused = true }
                .onChange(of: focused) { _, f in
                    if !f && model.searchText.isEmpty { collapse(clear: false) }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
            } else {
                Button { withAnimation(.snappy(duration: 0.2)) { model.searchExpanded = true } } label: {
                    Label("검색", systemImage: "magnifyingglass")
                }
                .help("검색")
            }
        }
        .onChange(of: model.searchExpanded) { _, e in if e { focused = true } }
    }

    private func collapse(clear: Bool) {
        if clear { model.searchText = "" }
        withAnimation(.snappy(duration: 0.2)) { model.searchExpanded = false }
        focused = false
    }
}
