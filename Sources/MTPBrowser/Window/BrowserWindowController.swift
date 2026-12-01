import AppKit
import SwiftUI
import Combine
import MTPKit

/// Keeps track of open browser windows and which one is in front (for menu commands).
@MainActor
final class BrowserRegistry: ObservableObject {
    static let shared = BrowserRegistry()

    @Published private(set) var current: BrowserModel?
    private var controllers: [BrowserWindowController] = []

    var currentController: BrowserWindowController? {
        controllers.first { $0.window?.isKeyWindow == true } ?? controllers.last
    }

    func newWindow() { open(at: nil, tabOf: nil) }

    /// ⌘T / the tab bar's “+”: a new tab at the top of the current phone storage (Finder opens
    /// its default location there).
    func newTab(from host: BrowserWindowController? = nil) {
        guard let host = host ?? currentController else { newWindow(); return }
        open(at: host.model.location.map { $0.truncated(to: 0) }, tabOf: host)
    }

    /// 새로운 탭에서 열기: `folder` (in `model`'s current folder) in a new tab next to its window.
    func openInNewTab(_ folder: MTPObject, from model: BrowserModel) {
        guard folder.isFolder, let loc = model.location else { return }
        open(at: loc.appending(folder), tabOf: controllers.first { $0.model === model })
    }

    private func open(at loc: Location?, tabOf host: BrowserWindowController?) {
        let c = BrowserWindowController()
        controllers.append(c)
        if let loc { c.model.go(to: loc, recordHistory: false) }
        if let host, let hw = host.window, let w = c.window {
            hw.addTabbedWindow(w, ordered: .above)
            w.makeKeyAndOrderFront(nil)
        } else {
            c.showWindow(nil)
            c.window?.makeKeyAndOrderFront(nil)
        }
        current = c.model
    }

    func ensureWindow() {
        if controllers.isEmpty { newWindow() } else { currentController?.window?.makeKeyAndOrderFront(nil) }
    }

    func becameKey(_ c: BrowserWindowController) { current = c.model }

    func closed(_ c: BrowserWindowController) {
        controllers.removeAll { $0 === c }
        current = currentController?.model
    }
}

extension Notification.Name {
    static let mtpFocusSearch = Notification.Name("MTPBrowser.focusSearch")
}

private extension NSToolbarItem.Identifier {
    static let navigation = NSToolbarItem.Identifier("mtp.navigation")
    static let viewMode   = NSToolbarItem.Identifier("mtp.viewMode")
    static let sort       = NSToolbarItem.Identifier("mtp.sort")
    static let download   = NSToolbarItem.Identifier("mtp.download")
    static let upload     = NSToolbarItem.Identifier("mtp.upload")
    static let action     = NSToolbarItem.Identifier("mtp.action")
    static let device     = NSToolbarItem.Identifier("mtp.device")
    static let transfers  = NSToolbarItem.Identifier("mtp.transfers")
    static let search     = NSToolbarItem.Identifier("mtp.search")
}

private func symbol(_ name: String, _ label: String) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
}

/// One browser window, built the way Finder is: NSWindow + NSSplitViewController (floating glass
/// sidebar) + NSToolbar with standard items. Because the toolbar is AppKit's own, the search field
/// expands with the system animation and pushes neighbouring items into the ›› overflow menu,
/// bringing them back when it folds up — exactly like Finder. Sidebar and content are SwiftUI.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
                                     NSSearchFieldDelegate, NSMenuDelegate {
    let model = BrowserModel()
    private var cancellables = Set<AnyCancellable>()

    private var navItem: NSToolbarItemGroup?
    private var viewGroup: NSToolbarItemGroup?
    private var downloadItem: NSToolbarItem?
    private var uploadItem: NSToolbarItem?
    private var deviceItem: NSMenuToolbarItem?
    private var searchItem: NSSearchToolbarItem?
    private var transfersItem: NSToolbarItem?
    private let sortMenu = NSMenu()
    private let actionMenu = NSMenu()
    private let deviceMenu = NSMenu()
    private lazy var transfersPopover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = NSHostingController(rootView:
            TransfersView().environmentObject(TransferManager.shared))
        return p
    }()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "MTP 브라우저"
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 560, height: 340)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .automatic
        window.tabbingIdentifier = "MTPBrowserWindow"
        super.init(window: window)
        window.delegate = self

        let split = NSSplitViewController()
        let sidebar = NSHostingController(rootView: SidebarView()
            .environmentObject(model)
            .environmentObject(DeviceManager.shared))
        sidebar.sizingOptions = []
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 160
        sidebarItem.maximumThickness = 300
        sidebarItem.canCollapse = true
        let content = NSHostingController(rootView: BrowserContent()
            .environmentObject(model)
            .environmentObject(DeviceManager.shared)
            .environmentObject(TransferManager.shared))
        content.sizingOptions = []
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 360
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 920, height: 560))
        split.splitView.setPosition(190, ofDividerAt: 0)

        let toolbar = NSToolbar(identifier: "MTPBrowserToolbar.v2")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar

        sortMenu.delegate = self
        actionMenu.delegate = self
        deviceMenu.delegate = self

        if !window.setFrameUsingName("MTPBrowserWindow") { window.center() }
        window.setFrameAutosaveName("MTPBrowserWindow")

        bind()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Model → toolbar

    private var keyMonitor: Any?

    /// ⌘C / ⌘V / ⌥⌘V reach the browser even when the SwiftUI list has focus (it would otherwise
    /// swallow them). While a text field is being edited they are left to it.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let w = self.window, event.window === w, w.attachedSheet == nil else { return event }
            if let tv = w.firstResponder as? NSTextView, tv.isEditable || tv.isFieldEditor { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Match the physical key, not the typed character: with a Korean input source ⌘C
            // arrives as “ㅊ” and ⌘V as “ㅍ”.
            let key: String? = switch event.keyCode {
            case 8: "c"    // kVK_ANSI_C
            case 9: "v"    // kVK_ANSI_V
            case 17: "t"   // kVK_ANSI_T (⌘T new tab; “ㅅ” with a Korean input source)
            default: nil
            }
            guard mods.contains(.command), mods.isDisjoint(with: [.shift, .control]), let key else { return event }
            switch key {
            case "t":
                guard !mods.contains(.option) else { return event }
                BrowserRegistry.shared.newTab(from: self)
            case "c":
                self.model.copyItems()
            case "v" where mods.contains(.option):
                self.model.moveCopiedHere()
            default:
                self.model.paste()
            }
            return nil
        }
    }

    private func bind() {
        installKeyMonitor()
        model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                // objectWillChange fires before the change lands; read the new values next turn.
                DispatchQueue.main.async { self?.refresh() }
            }
            .store(in: &cancellables)

        DeviceManager.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }
            .store(in: &cancellables)

        // The transfers button appears only while there are transfers (progress itself shows in the copy window).
        TransferManager.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let tm = TransferManager.shared
                    self.setTransfersVisible(!tm.items.isEmpty)
                    let n = tm.active.count
                    self.transfersItem?.image = symbol(n > 0 ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle", "전송")
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .mtpFocusSearch)
            .sink { [weak self] _ in
                guard let self, self.window?.isKeyWindow == true else { return }
                self.searchItem?.beginSearchInteraction()
            }
            .store(in: &cancellables)
        refresh()
    }

    private func refresh() {
        window?.title = model.title
        if let nav = navItem, nav.subitems.count == 2 {
            nav.subitems[0].isEnabled = model.canGoBack
            nav.subitems[1].isEnabled = model.canGoForward
        }
        if let g = viewGroup, let i = ViewMode.allCases.firstIndex(of: model.viewMode), g.selectedIndex != i {
            g.selectedIndex = i
        }
        downloadItem?.isEnabled = !model.selection.isEmpty
        uploadItem?.isEnabled = model.location != nil
        if let d = deviceItem {
            let e = model.entry
            d.image = symbol(e?.symbolName ?? "cable.connector", e?.name ?? "기기")
            d.label = e?.name ?? "기기"
            d.toolTip = e.map { "“\($0.name)”" } ?? "연결된 기기 없음"
        }
        if let field = searchItem?.searchField, field.stringValue != model.searchText {
            field.stringValue = model.searchText
        }
    }

    private func setTransfersVisible(_ visible: Bool) {
        guard let toolbar = window?.toolbar else { return }
        let idx = toolbar.items.firstIndex { $0.itemIdentifier == .transfers }
        if visible, idx == nil {
            let at = toolbar.items.firstIndex { $0.itemIdentifier == .search } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: .transfers, at: at)
        } else if !visible, let idx {
            if transfersPopover.isShown { transfersPopover.close() }
            toolbar.removeItem(at: idx)
        }
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .navigation,
         .viewMode, .sort, .download, .upload, .action, .device, .search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.transfers, .space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .navigation:
            let g = NSToolbarItemGroup(itemIdentifier: id,
                                       images: [symbol("chevron.left", "뒤로"), symbol("chevron.right", "앞으로")],
                                       selectionMode: .momentary, labels: ["뒤로", "앞으로"],
                                       target: self, action: #selector(navigate(_:)))
            g.label = "뒤로/앞으로"
            g.isNavigational = true
            g.controlRepresentation = .expanded   // never fold ‹ › into a pop-up; others overflow first
            g.autovalidates = false
            g.visibilityPriority = .high
            navItem = g
            return g

        case .viewMode:
            // Finder's “보기” pop-up: current view's icon with ⌃⌄; text-only menu over the button.
            let modes = ViewMode.allCases
            let g = NSToolbarItemGroup(itemIdentifier: id,
                                       images: modes.map { symbol($0.symbol, $0.title) },
                                       selectionMode: .selectOne, labels: modes.map(\.title),
                                       target: self, action: #selector(viewModeGroup(_:)))
            g.label = "보기"
            g.toolTip = "항목 보기 방식 변경"
            g.controlRepresentation = .collapsed
            g.selectedIndex = modes.firstIndex(of: model.viewMode) ?? 0
            g.visibilityPriority = .high
            viewGroup = g
            return g

        case .sort:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "정렬"
            item.toolTip = "항목 정렬 방식 변경"
            item.image = symbol("square.grid.3x1.below.line.grid.1x2", "정렬")
            item.menu = sortMenu
            item.showsIndicator = true
            return item

        case .download:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Mac으로 받기"
            item.toolTip = "선택한 항목을 Mac으로 받기"
            item.image = symbol("square.and.arrow.down", "Mac으로 받기")
            item.target = self
            item.action = #selector(download(_:))
            item.autovalidates = false
            item.visibilityPriority = .low
            downloadItem = item
            return item

        case .upload:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Mac에서 올리기"
            item.toolTip = "Mac의 파일을 이 폴더에 올리기"
            item.image = symbol("square.and.arrow.up", "Mac에서 올리기")
            item.target = self
            item.action = #selector(upload(_:))
            item.autovalidates = false
            item.visibilityPriority = .low
            uploadItem = item
            return item

        case .action:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "동작"
            item.toolTip = "선택한 항목으로 작업 수행"
            item.image = symbol("ellipsis", "동작")
            item.menu = actionMenu
            item.showsIndicator = false
            item.visibilityPriority = .low
            return item

        case .device:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "기기"
            item.image = symbol("cable.connector", "기기")
            item.menu = deviceMenu
            item.showsIndicator = true
            item.visibilityPriority = .low
            deviceItem = item
            return item

        case .transfers:
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "전송"
            item.toolTip = "전송"
            item.image = symbol("arrow.up.arrow.down.circle", "전송")
            item.target = self
            item.action = #selector(toggleTransfers(_:))
            transfersItem = item
            return item

        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.label = "검색"
            item.searchField.placeholderString = "검색"
            item.searchField.delegate = self
            item.resignsFirstResponderWithCancel = true
            item.preferredWidthForSearchField = 260
            item.visibilityPriority = .high
            // Finder keeps search as a round button until it's used, however wide the window is.
            // AppKit has this switch but doesn't publish it, so set it only where it exists.
            if item.responds(to: NSSelectorFromString("setPrefersCompactRepresentation:")) {
                item.setValue(true, forKey: "prefersCompactRepresentation")
            }
            searchItem = item
            return item

        default:
            return nil
        }
    }

    // MARK: Actions

    @objc private func navigate(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { model.goBack() } else { model.goForward() }
    }

    @objc private func viewModeGroup(_ sender: NSToolbarItemGroup) {
        let modes = ViewMode.allCases
        guard sender.selectedIndex >= 0, sender.selectedIndex < modes.count else { return }
        model.viewMode = modes[sender.selectedIndex]
    }

    @objc private func toggleTransfers(_ sender: Any?) {
        if transfersPopover.isShown { transfersPopover.close() } else { showTransfers() }
    }

    private func showTransfers() {
        guard let item = transfersItem, !transfersPopover.isShown, item.toolbar != nil else { return }
        transfersPopover.show(relativeTo: item)
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField else { return }
        model.searchText = field.stringValue
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        model.searchText = ""
    }

    /// Esc clears the search and folds the field back into the round button, like Finder.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard control === searchItem?.searchField, sel == #selector(NSResponder.cancelOperation(_:)) else { return false }
        searchItem?.searchField.stringValue = ""
        model.searchText = ""
        searchItem?.endSearchInteraction()
        return true
    }

    // MARK: Menus (sort / action / device), built when opened

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === sortMenu { buildSortMenu(menu) }
        else if menu === actionMenu { buildActionMenu(menu) }
        else if menu === deviceMenu { buildDeviceMenu(menu) }
    }

    private func add(_ menu: NSMenu, _ title: String, _ sel: Selector?, enabled: Bool = true,
                     state: NSControl.StateValue = .off, tag: Int = 0) {
        let mi = NSMenuItem(title: title, action: enabled ? sel : nil, keyEquivalent: "")
        mi.target = self
        mi.state = state
        mi.tag = tag
        menu.addItem(mi)
    }

    private enum SortKey: Int { case name, date, size, kind }

    private var currentSortKey: SortKey {
        guard let kp = model.sortOrder.first?.keyPath else { return .name }
        if kp == \MTPObject.sortDate as PartialKeyPath<MTPObject> { return .date }
        if kp == \MTPObject.sortSize as PartialKeyPath<MTPObject> { return .size }
        if kp == \MTPObject.kindName as PartialKeyPath<MTPObject> { return .kind }
        return .name
    }

    private func buildSortMenu(_ menu: NSMenu) {
        menu.addItem(.sectionHeader(title: "정렬 기준"))
        for (k, title) in [(SortKey.name, "이름"), (.date, "수정일"), (.size, "크기"), (.kind, "종류")] {
            add(menu, title, #selector(setSort(_:)), state: currentSortKey == k ? .on : .off, tag: k.rawValue)
        }
        menu.addItem(.separator())
        add(menu, "폴더를 위에 표시", #selector(toggleFoldersFirst(_:)), state: model.foldersFirst ? .on : .off)
        add(menu, "숨김 파일 보기", #selector(toggleHidden(_:)), state: model.showHidden ? .on : .off)
    }

    @objc private func setSort(_ sender: NSMenuItem) {
        switch SortKey(rawValue: sender.tag) ?? .name {
        case .name: model.sortOrder = [KeyPathComparator(\MTPObject.name, comparator: .localizedStandard)]
        case .date: model.sortOrder = [KeyPathComparator(\MTPObject.sortDate, order: .reverse)]
        case .size: model.sortOrder = [KeyPathComparator(\MTPObject.sortSize, order: .reverse)]
        case .kind: model.sortOrder = [KeyPathComparator(\MTPObject.kindName, comparator: .localizedStandard)]
        }
        // In the icon view, sorting from the toolbar keeps the icons sorted (like Finder's 다음으로 정렬).
        if model.viewMode == .icons {
            let key: IconArrangement = switch SortKey(rawValue: sender.tag) ?? .name {
            case .name: .name
            case .date: .modified
            case .size: .size
            case .kind: .kind
            }
            model.iconArrangement = key
        }
    }
    @objc private func toggleFoldersFirst(_ sender: Any?) { model.foldersFirst.toggle() }
    @objc private func toggleHidden(_ sender: Any?) { model.showHidden.toggle() }

    private func buildActionMenu(_ menu: NSMenu) {
        let hasLoc = model.location != nil
        let sel = model.selectedItems
        add(menu, "새로운 폴더", #selector(newFolder(_:)), enabled: hasLoc)
        add(menu, "Mac에서 올리기…", #selector(upload(_:)), enabled: hasLoc)
        if model.canPaste { add(menu, "항목 붙여넣기", #selector(pasteItems(_:))) }
        if !sel.isEmpty {
            menu.addItem(.separator())
            add(menu, "열기", #selector(openSel(_:)))
            if sel.count == 1, sel[0].isFolder { add(menu, "새로운 탭에서 열기", #selector(openInTab(_:))) }
            add(menu, sel.count == 1 ? "“\(sel[0].name)” 복사하기" : "\(sel.count)개 항목 복사하기", #selector(copySel(_:)))
            add(menu, "다운로드 폴더로 받기", #selector(download(_:)))
            add(menu, "다른 위치로 다운로드…", #selector(downloadTo(_:)))
            menu.addItem(.separator())
            if sel.count == 1 {
                add(menu, "정보 가져오기", #selector(info(_:)))
                add(menu, "이름 변경", #selector(rename(_:)))
                add(menu, "경로 복사", #selector(copyPath(_:)))
            }
            add(menu, "삭제…", #selector(delete(_:)))
        }
        menu.addItem(.separator())
        add(menu, "새로고침", #selector(refreshFolder(_:)), enabled: hasLoc)
    }

    private func buildDeviceMenu(_ menu: NSMenu) {
        guard let e = model.entry else {
            add(menu, "기기 다시 검색", #selector(rescan(_:)))
            return
        }
        if e.mountPath != nil {
            add(menu, "Finder에서 열기", #selector(openInFinder(_:)))
        } else {
            add(menu, "Finder에 드라이브로 연결", #selector(openInFinder(_:)))
        }
        menu.addItem(.separator())
        add(menu, "다시 연결", #selector(reconnect(_:)))
        add(menu, "연결 해제", #selector(eject(_:)))
        if let info = e.info {
            menu.addItem(.separator())
            add(menu, "\(info.manufacturer) \(info.model)", nil, enabled: false)
            if !info.deviceVersion.isEmpty { add(menu, "버전 \(info.deviceVersion)", nil, enabled: false) }
        }
    }

    @objc private func newFolder(_ s: Any?) { model.beginNewFolder() }
    @objc private func copySel(_ s: Any?) { model.copyItems() }
    @objc private func pasteItems(_ s: Any?) { model.paste() }
    @objc private func upload(_ s: Any?) { model.uploadWithPanel() }
    @objc private func openSel(_ s: Any?) { model.openSelection() }
    @objc private func openInTab(_ s: Any?) {
        if let f = model.selectedItems.first { BrowserRegistry.shared.openInNewTab(f, from: model) }
    }
    @objc private func download(_ s: Any?) { model.download(model.selectedItems) }
    @objc private func downloadTo(_ s: Any?) { model.downloadWithPanel(model.selectedItems) }
    @objc private func info(_ s: Any?) { model.infoTarget = model.selectedItems.first }
    @objc private func rename(_ s: Any?) { model.beginRename() }
    @objc private func copyPath(_ s: Any?) { if let o = model.selectedItems.first { model.copyPath(o) } }
    @objc private func delete(_ s: Any?) { model.requestDelete() }
    @objc private func refreshFolder(_ s: Any?) { model.refresh() }
    @objc private func rescan(_ s: Any?) { DeviceManager.shared.scan() }
    @objc private func reconnect(_ s: Any?) { if let e = model.entry { DeviceManager.shared.retry(e) } }
    @objc private func eject(_ s: Any?) { if let e = model.entry { DeviceManager.shared.eject(e) } }

    @objc private func openInFinder(_ sender: Any?) {
        guard let e = model.entry else { return }
        if let p = e.mountPath { FinderMount.reveal(p); return }
        Task { await e.mountInFinder(); if let p = e.mountPath { FinderMount.reveal(p) } }
    }

    // MARK: Tabs

    /// The tab bar's “+” button (and ⌘T via the responder chain).
    @IBAction override func newWindowForTab(_ sender: Any?) {
        BrowserRegistry.shared.newTab(from: self)
    }

    // MARK: NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) { BrowserRegistry.shared.becameKey(self) }

    func windowWillClose(_ notification: Notification) {
        cancellables.removeAll()
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        BrowserRegistry.shared.closed(self)
    }
}
