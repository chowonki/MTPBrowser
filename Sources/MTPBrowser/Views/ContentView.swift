import SwiftUI
import QuickLook
import AppKit
import MTPKit

/// Content pane of a browser window. The window, sidebar split and toolbar are AppKit
/// (see BrowserWindowController) so the toolbar behaves exactly like Finder's.
struct BrowserContent: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        DetailView()
            .modifier(BrowserAlerts())
            .sheet(item: $model.infoTarget) { obj in
                InfoSheet(object: obj)
            }
            .quickLookPreview($model.quickLookURL)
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
