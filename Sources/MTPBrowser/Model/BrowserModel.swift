import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers
import MTPKit

struct FolderRef: Hashable, Codable {
    var handle: UInt32
    var name: String
}

/// A place in the device: device + storage + folder path (path[0] is the storage root).
struct Location: Hashable {
    var deviceID: String
    var storageID: UInt32
    var path: [FolderRef]

    var folder: FolderRef { path.last! }
    var isRoot: Bool { path.count <= 1 }

    func appending(_ obj: MTPObject) -> Location {
        var l = self
        l.path.append(FolderRef(handle: obj.handle, name: obj.name))
        return l
    }

    func truncated(to index: Int) -> Location {
        var l = self
        l.path = Array(path.prefix(index + 1))
        return l
    }
}

struct FolderKey: Hashable {
    var deviceID: String
    var storageID: UInt32
    var handle: UInt32
}

enum ViewMode: String, CaseIterable, Identifiable {
    case icons, list, columns, gallery
    var id: String { rawValue }
    var title: String {
        switch self { case .icons: "아이콘"; case .list: "목록"; case .columns: "계층"; case .gallery: "갤러리" }
    }
    var symbol: String {
        switch self {
        case .icons: "square.grid.2x2"
        case .list: "list.bullet"
        case .columns: "rectangle.split.3x1"
        case .gallery: "squares.below.rectangle"
        }
    }
}

struct Favorite: Codable, Hashable, Identifiable {
    var deviceSerial: String
    var storageID: UInt32
    var path: [FolderRef]
    var id: String { "\(deviceSerial)/\(storageID)/" + path.map(\.name).joined(separator: "/") }
    var name: String { path.last?.name ?? "" }
}

enum SidebarItem: Hashable {
    case storage(device: String, storage: UInt32)
    case favorite(String)
}

@MainActor
final class BrowserModel: ObservableObject {
    let devices: DeviceManager
    let transfers = TransferManager.shared

    @Published private(set) var location: Location?
    @Published private(set) var items: [MTPObject] = []
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    @Published var selection = Set<UInt32>()
    @Published var searchText = ""
    @Published var searchExpanded = false
    @Published var sortOrder: [KeyPathComparator<MTPObject>] = [KeyPathComparator(\MTPObject.name, comparator: .localizedStandard)]
    @Published var viewMode: ViewMode {
        didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: "viewMode") }
    }
    @Published var iconSize: Double {
        didSet { UserDefaults.standard.set(iconSize, forKey: "iconSize") }
    }
    @Published var favorites: [Favorite] = []

    /// Icon view “다음으로 정렬”: free placement, snap-to-grid, or kept sorted by a key.
    @Published var iconArrangement: IconArrangement {
        didSet {
            UserDefaults.standard.set(iconArrangement.rawValue, forKey: "iconArrangement")
            if let order = iconArrangement.sortOrder { sortOrder = order }
        }
    }
    /// Free icon positions in the current folder, by item name (top-left of the icon cell).
    @Published var iconPositions: [String: CGPoint] = [:]
    /// Width of the icon canvas, reported by the icon view (used to lay out and clean up).
    var iconCanvasWidth: CGFloat = 600

    // Sheets / alerts
    @Published var renameTarget: MTPObject?
    @Published var renameText = ""
    @Published var showNewFolder = false
    @Published var newFolderName = "무제 폴더"
    @Published var deleteCandidates: [MTPObject] = []
    @Published var infoTarget: MTPObject?
    @Published var quickLookURL: URL?

    /// Folder contents cache (used by column view and for instant back navigation).
    @Published private(set) var cache: [FolderKey: [MTPObject]] = [:]
    /// Columns view: file selected in the last column.
    @Published var columnPreview: MTPObject?

    private(set) var backStack: [Location] = []
    private(set) var forwardStack: [Location] = []
    private var loadTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    @Published var showHidden = UserDefaults.standard.bool(forKey: "showHidden") {
        didSet { UserDefaults.standard.set(showHidden, forKey: "showHidden") }
    }
    @Published var foldersFirst = UserDefaults.standard.object(forKey: "foldersFirst") as? Bool ?? true {
        didSet { UserDefaults.standard.set(foldersFirst, forKey: "foldersFirst") }
    }
    var confirmDelete: Bool { UserDefaults.standard.object(forKey: "confirmDelete") as? Bool ?? true }

    init(devices: DeviceManager? = nil) {
        self.devices = devices ?? .shared
        viewMode = ViewMode(rawValue: UserDefaults.standard.string(forKey: "viewMode") ?? "") ?? .list
        let s = UserDefaults.standard.double(forKey: "iconSize")
        iconSize = s == 0 ? 64 : s
        iconArrangement = IconArrangement(rawValue: UserDefaults.standard.string(forKey: "iconArrangement") ?? "") ?? .none
        loadFavorites()

        // React to devices appearing / vanishing.
        self.devices.$devices
            .receive(on: RunLoop.main)
            .sink { [weak self] list in self?.devicesChanged(list) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .favoritesChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reloadFavorites() }
            .store(in: &cancellables)
        // Finder changed something on the device through the mounted volume.
        NotificationCenter.default.publisher(for: .deviceContentChanged)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.clearCache()
                self.refresh()
            }
            .store(in: &cancellables)
        // Settings window changed a preference.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let h = UserDefaults.standard.bool(forKey: "showHidden")
                if h != self.showHidden { self.showHidden = h }
                let f = UserDefaults.standard.object(forKey: "foldersFirst") as? Bool ?? true
                if f != self.foldersFirst { self.foldersFirst = f }
            }
            .store(in: &cancellables)
    }

    // MARK: Derived

    var entry: DeviceEntry? { devices.entry(location?.deviceID) }
    var storage: MTPStorage? {
        guard let l = location else { return nil }
        return entry?.storage(l.storageID)
    }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { !(location?.isRoot ?? true) }

    var title: String {
        guard let l = location else { return "MTP 브라우저" }
        if l.isRoot { return storage?.displayName ?? entry?.name ?? "" }
        return l.folder.name
    }

    var displayedItems: [MTPObject] { arrange(items) }

    func arrange(_ list: [MTPObject]) -> [MTPObject] {
        var l = list
        if !showHidden { l = l.filter { !$0.isHidden } }
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { l = l.filter { $0.name.localizedCaseInsensitiveContains(q) } }
        l.sort(using: sortOrder)
        if foldersFirst {
            l = l.filter(\.isFolder) + l.filter { !$0.isFolder }
        }
        return l
    }

    var selectedItems: [MTPObject] { items.filter { selection.contains($0.handle) } }

    var statusText: String {
        let n = displayedItems.count
        var s = "\(n)개 항목"
        if selection.count > 0 { s = "\(n)개 중 \(selection.count)개 선택됨" }
        if let st = storage { s += ", \(Formatters.size(st.freeSpace)) 사용 가능" }
        return s
    }

    var sidebarSelection: SidebarItem? {
        guard let l = location else { return nil }
        if let serial = entry?.serial,
           let fav = favorites.first(where: { $0.deviceSerial == serial && $0.storageID == l.storageID && $0.path.map(\.name) == l.path.dropFirst().map(\.name) }) {
            return .favorite(fav.id)
        }
        return .storage(device: l.deviceID, storage: l.storageID)
    }

    // MARK: Navigation

    func open(device: DeviceEntry, storage: MTPStorage) {
        let loc = Location(deviceID: device.id, storageID: storage.id,
                           path: [FolderRef(handle: MTPDevice.rootHandle, name: storage.displayName)])
        go(to: loc)
    }

    func selectSidebar(_ item: SidebarItem?) {
        switch item {
        case let .storage(dev, sid):
            guard let e = devices.entry(dev), let s = e.storage(sid) else { return }
            if location?.deviceID == dev && location?.storageID == sid && location?.isRoot == true { return }
            open(device: e, storage: s)
        case let .favorite(fid):
            guard let fav = favorites.first(where: { $0.id == fid }) else { return }
            openFavorite(fav)
        case nil: break
        }
    }

    func go(to loc: Location, recordHistory: Bool = true) {
        if loc == location { refresh(); return }
        if recordHistory, let cur = location {
            backStack.append(cur)
            if backStack.count > 100 { backStack.removeFirst() }
            forwardStack.removeAll()
        }
        location = loc
        loadIconPositions()
        selection = []
        columnPreview = nil
        searchText = ""
        let key = FolderKey(deviceID: loc.deviceID, storageID: loc.storageID, handle: loc.folder.handle)
        items = cache[key] ?? []
        load(loc)
    }

    func goBack() {
        guard let prev = backStack.popLast() else { return }
        if let cur = location { forwardStack.append(cur) }
        let child = location?.folder.handle
        go(to: prev, recordHistory: false)
        if let child { selection = [child] }
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let cur = location { backStack.append(cur) }
        go(to: next, recordHistory: false)
    }

    func goUp() {
        guard let l = location, !l.isRoot else { return }
        let child = l.folder.handle
        go(to: l.truncated(to: l.path.count - 2))
        selection = [child]
    }

    func goToPathIndex(_ i: Int) {
        guard let l = location, i < l.path.count else { return }
        go(to: l.truncated(to: i))
    }

    func refresh() {
        guard let l = location else { return }
        load(l)
    }

    private func load(_ loc: Location) {
        loadTask?.cancel()
        guard let e = devices.entry(loc.deviceID) else { return }
        isLoading = true
        errorMessage = nil
        loadTask = Task {
            do {
                let list = try await e.device.list(storage: loc.storageID, parent: loc.folder.handle)
                guard !Task.isCancelled, location == loc else { return }
                cache[FolderKey(deviceID: loc.deviceID, storageID: loc.storageID, handle: loc.folder.handle)] = list
                items = list
                selection = selection.intersection(Set(list.map(\.handle)))
            } catch {
                guard !Task.isCancelled, location == loc else { return }
                errorMessage = error.localizedDescription
            }
            if location == loc { isLoading = false }
        }
    }

    func clearCache() { cache.removeAll() }

    /// Lists a folder for the column view (cached).
    func children(of key: FolderKey) -> [MTPObject]? { cache[key].map(arrange) }

    func loadChildren(_ key: FolderKey) {
        guard cache[key] == nil, let e = devices.entry(key.deviceID) else { return }
        Task {
            if let list = try? await e.device.list(storage: key.storageID, parent: key.handle) {
                cache[key] = list
            }
        }
    }

    private func devicesChanged(_ list: [DeviceEntry]) {
        if let l = location, !list.contains(where: { $0.id == l.deviceID }) {
            location = nil
            items = []
            selection = []
            backStack.removeAll { $0.deviceID == l.deviceID }
            forwardStack.removeAll { $0.deviceID == l.deviceID }
            cache = cache.filter { $0.key.deviceID != l.deviceID }
        }
        if location == nil { autoOpenFirst(list) }
    }

    /// Opens the first storage of the first ready device when nothing is shown.
    func autoOpenFirst(_ list: [DeviceEntry]? = nil) {
        guard location == nil else { return }
        for e in list ?? devices.devices {
            if let s = e.storages.first { open(device: e, storage: s); return }
        }
    }

    // MARK: Opening items

    func open(_ obj: MTPObject) {
        guard let l = location else { return }
        if obj.isFolder {
            go(to: l.appending(obj))
        } else {
            Task { await openFile(obj) }
        }
    }

    func openSelection() {
        let sel = selectedItems
        if sel.count == 1 { open(sel[0]) }
        else { for o in sel where !o.isFolder { Task { await openFile(o) } } }
    }

    private func fetchToTemp(_ obj: MTPObject) async throws -> URL {
        guard let e = entry else { throw MTPError.notConnected }
        let folder = FileOps.newTempFolder()
        let url = folder.appendingPathComponent(obj.name)
        let item = TransferItem(kind: .download, title: obj.name)
        item.total = obj.size; item.filesTotal = 1
        item.showsInCopyWindow = false
        if obj.size > 8 << 20 { transfers.add(item) } else { item.control.onProgress = nil }
        do {
            try await e.device.download(obj.handle, size: obj.size, to: url, control: item.control)
            item.status = .finished
            item.done = obj.size
            item.localURL = url
            return url
        } catch {
            item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
            throw error
        }
    }

    private var previewFiles: [UInt32: URL] = [:]

    /// Full-size image for the gallery view (downloaded once to a temp file, then reused).
    func previewImage(_ obj: MTPObject) async -> NSImage? {
        guard obj.isImage, obj.size < 60 << 20 else { return nil }
        if let u = previewFiles[obj.handle], let img = NSImage(contentsOf: u) { return img }
        guard let u = try? await fetchToTemp(obj) else { return nil }
        previewFiles[obj.handle] = u
        return NSImage(contentsOf: u)
    }

    func openFile(_ obj: MTPObject) async {
        do {
            let url = try await fetchToTemp(obj)
            NSWorkspace.shared.open(url)
        } catch {
            if case MTPError.cancelled = error { return }
            errorMessage = "“\(obj.name)” 열기 실패: \(error.localizedDescription)"
        }
    }

    func quickLook() {
        if quickLookURL != nil { quickLookURL = nil; return }
        guard let obj = selectedItems.first ?? columnPreview, !obj.isFolder else { return }
        Task {
            if let url = try? await fetchToTemp(obj) { quickLookURL = url }
        }
    }

    // MARK: File operations

    func download(_ objs: [MTPObject], to folder: URL? = nil, reveal: Bool = true) {
        guard let e = entry, !objs.isEmpty else { return }
        let dest = folder ?? AppSettings.downloadFolder
        let title = objs.count == 1 ? objs[0].name : "\(objs.count)개 항목"
        let item = TransferItem(kind: .download, title: title)
        item.subject = objs.count == 1 ? objs[0].name : nil
        item.destination = FileManager.default.displayName(atPath: dest.path)
        transfers.add(item)
        let resolver = ConflictResolver()
        Task {
            do {
                let (bytes, files) = try await FileOps.measure(objs, entry: e)
                item.total = bytes; item.filesTotal = files
                let urls = try await FileOps.download(objs, from: e, into: dest, item: item, resolver: resolver)
                item.status = .finished
                item.done = item.total
                item.localURL = urls.first
                if reveal, !urls.isEmpty, AppSettings.revealAfterDownload {
                    NSWorkspace.shared.activateFileViewerSelecting(urls)
                }
            } catch is StopTransfer {
                item.status = .cancelled
            } catch {
                item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    func downloadWithPanel(_ objs: [MTPObject]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "여기에 다운로드"
        panel.message = "\(objs.count)개 항목을 저장할 폴더를 선택하세요"
        panel.directoryURL = AppSettings.downloadFolder
        if panel.runModal() == .OK, let url = panel.url { download(objs, to: url) }
    }

    func uploadWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "업로드"
        panel.message = "“\(title)”에 올릴 파일이나 폴더를 선택하세요"
        if panel.runModal() == .OK { upload(panel.urls, into: nil) }
    }

    /// Upload into `folder` (nil = current folder). `chime`: play the alert sound when done (paste).
    func upload(_ urls: [URL], into folder: MTPObject?, chime: Bool = false) {
        guard let l = location, let e = entry, !urls.isEmpty else { return }
        if storage?.isReadOnly == true { errorMessage = "읽기 전용 저장소입니다."; return }
        let parent = folder?.handle ?? l.folder.handle
        let key = FolderKey(deviceID: l.deviceID, storageID: l.storageID, handle: parent)
        let title = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count)개 항목"
        let item = TransferItem(kind: .upload, title: title)
        item.subject = urls.count == 1 ? urls[0].lastPathComponent : nil
        item.destination = folder?.name ?? self.title
        let (bytes, files) = FileOps.localMeasure(urls)
        item.total = bytes; item.filesTotal = files
        transfers.add(item)
        let resolver = ConflictResolver()
        Task {
            do {
                let existing: [MTPObject]
                if let c = cache[key] { existing = c }
                else { existing = (try? await e.device.list(storage: l.storageID, parent: parent)) ?? [] }
                try await FileOps.upload(urls, to: e, storage: l.storageID, parent: parent,
                                         existing: existing, item: item, resolver: resolver)
                item.status = .finished
                if chime { PasteSound.play() }
                item.done = item.total
            } catch is StopTransfer {
                item.status = .cancelled
            } catch {
                item.status = item.control.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
            cache[key] = nil
            if location?.folder.handle == parent || folder != nil { refresh() }
            await e.refreshStorages()
        }
    }

    func beginNewFolder() {
        guard location != nil else { return }
        let names = Set(items.map { $0.name.lowercased() })
        newFolderName = ConflictResolver.uniqueName("무제 폴더", existing: names)
        showNewFolder = true
    }

    func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let l = location, let e = entry, !name.isEmpty else { return }
        if items.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            errorMessage = "“\(name)” 이름이 이미 사용 중입니다."; return
        }
        Task {
            do {
                let f = try await e.device.createFolder(name: name, storage: l.storageID, parent: l.folder.handle)
                if location == l {
                    items.append(f)
                    selection = [f.handle]
                }
                refresh()
            } catch { errorMessage = "폴더를 만들 수 없습니다: \(error.localizedDescription)" }
        }
    }

    func beginRename(_ obj: MTPObject? = nil) {
        guard let o = obj ?? (selectedItems.count == 1 ? selectedItems.first : nil) else { return }
        renameText = o.name
        renameTarget = o
    }

    func commitRename() {
        guard let o = renameTarget, let e = entry else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, name != o.name else { return }
        if name.contains("/") { errorMessage = "이름에 “/”를 사용할 수 없습니다."; return }
        if items.contains(where: { $0.name.lowercased() == name.lowercased() && $0.handle != o.handle }) {
            errorMessage = "“\(name)” 이름이 이미 사용 중입니다."; return
        }
        Task {
            do {
                try await e.device.rename(o.handle, to: name)
                if let i = items.firstIndex(where: { $0.handle == o.handle }) { items[i].name = name }
                refresh()
            } catch { errorMessage = "이름을 변경할 수 없습니다: \(error.localizedDescription)" }
        }
    }

    func requestDelete(_ objs: [MTPObject]? = nil) {
        let targets = objs ?? selectedItems
        guard !targets.isEmpty else { return }
        if confirmDelete { deleteCandidates = targets } else { performDelete(targets) }
    }

    func performDelete(_ objs: [MTPObject]? = nil) {
        let targets = objs ?? deleteCandidates
        deleteCandidates = []
        guard let e = entry, !targets.isEmpty else { return }
        Task {
            var failures: [String] = []
            for o in targets {
                do {
                    try await e.device.delete(o.handle)
                    items.removeAll { $0.handle == o.handle }
                    selection.remove(o.handle)
                } catch { failures.append("\(o.name): \(error.localizedDescription)") }
            }
            if !failures.isEmpty { errorMessage = "삭제하지 못한 항목:\n" + failures.joined(separator: "\n") }
            refresh()
            await e.refreshStorages()
        }
    }

    /// Moves objects (dragged inside the app) into a folder on the same device.
    func move(_ payload: [DragPayload], into folder: MTPObject?, chime: Bool = false) {
        guard let l = location, let e = entry else { return }
        let parent = folder?.handle ?? l.folder.handle
        // Never "move" into the folder an item is already in (Android drops it from its index),
        // nor a folder into itself.
        let movable = payload.filter { $0.deviceID == l.deviceID && $0.handle != parent && $0.parent != parent }
        guard !movable.isEmpty else { return }
        guard e.device.supportsMove else { errorMessage = "이 기기는 기기 내 이동을 지원하지 않습니다."; return }
        Task {
            var failed = false
            for p in movable {
                do { try await e.device.move(p.handle, storage: l.storageID, parent: parent) }
                catch { failed = true; errorMessage = "“\(p.name)” 이동 실패: \(error.localizedDescription)" }
            }
            if chime && !failed { PasteSound.play() }
            cache = cache.filter { $0.key.deviceID != l.deviceID }
            refresh()
        }
    }

    // MARK: Favorites

    private func loadFavorites() {
        if let d = UserDefaults.standard.data(forKey: "favorites"),
           let f = try? JSONDecoder().decode([Favorite].self, from: d) { favorites = f }
    }

    private func saveFavorites() {
        if let d = try? JSONEncoder().encode(favorites) { UserDefaults.standard.set(d, forKey: "favorites") }
        NotificationCenter.default.post(name: .favoritesChanged, object: nil)
    }

    func reloadFavorites() { loadFavorites() }

    func addFavorite(_ obj: MTPObject? = nil) {
        guard let l = location, let e = entry else { return }
        var path = Array(l.path.dropFirst())
        if let obj, obj.isFolder { path.append(FolderRef(handle: obj.handle, name: obj.name)) }
        guard !path.isEmpty else { return }
        let fav = Favorite(deviceSerial: e.serial, storageID: l.storageID, path: path)
        guard !favorites.contains(fav) else { return }
        favorites.append(fav)
        saveFavorites()
    }

    func removeFavorite(_ fav: Favorite) {
        favorites.removeAll { $0 == fav }
        saveFavorites()
    }

    func favorites(for e: DeviceEntry) -> [Favorite] { favorites.filter { $0.deviceSerial == e.serial } }

    func openFavorite(_ fav: Favorite) {
        guard let e = devices.devices.first(where: { $0.serial == fav.deviceSerial }),
              let s = e.storage(fav.storageID) ?? e.storages.first else { return }
        let root = FolderRef(handle: MTPDevice.rootHandle, name: s.displayName)
        // Handles can change between sessions — re-resolve by name.
        Task {
            var path = [root]
            var parent = MTPDevice.rootHandle
            for comp in fav.path {
                guard let kids = try? await e.device.list(storage: s.id, parent: parent),
                      let match = kids.first(where: { $0.isFolder && $0.name == comp.name }) else {
                    errorMessage = "즐겨찾기 폴더 “\(fav.name)”를 찾을 수 없습니다."
                    break
                }
                path.append(FolderRef(handle: match.handle, name: match.name))
                parent = match.handle
            }
            go(to: Location(deviceID: e.id, storageID: s.id, path: path))
        }
    }

    // MARK: Misc

    func copyPath(_ obj: MTPObject? = nil) {
        guard let l = location else { return }
        var comps = l.path.map(\.name)
        if let obj { comps.append(obj.name) }
        let s = (entry?.name ?? "") + "/" + comps.joined(separator: "/")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func selectAll() { selection = Set(displayedItems.map(\.handle)) }

    func dragPayload(for obj: MTPObject) -> DragPayload? {
        guard let l = location else { return nil }
        return DragPayload(deviceID: l.deviceID, storageID: obj.storageID, handle: obj.handle,
                           parent: obj.parent == 0 ? MTPDevice.rootHandle : obj.parent,
                           name: obj.name, isFolder: obj.isFolder, size: obj.size)
    }
}

extension Notification.Name {
    static let favoritesChanged = Notification.Name("MTPBrowser.favoritesChanged")
}

enum AppSettings {
    static var downloadFolder: URL {
        if let p = UserDefaults.standard.string(forKey: "downloadFolder"), !p.isEmpty {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }

    static var revealAfterDownload: Bool {
        UserDefaults.standard.object(forKey: "revealAfterDownload") as? Bool ?? true
    }
}
