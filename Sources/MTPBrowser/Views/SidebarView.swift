import SwiftUI
import MTPKit

struct SidebarView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        List(selection: Binding(get: { model.sidebarSelection },
                                set: { model.selectSidebar($0) })) {
            let favs = model.favorites.filter { f in devices.devices.contains { $0.serial == f.deviceSerial } }
            if !favs.isEmpty {
                Section("즐겨찾기") {
                    ForEach(favs) { fav in
                        Label {
                            Text(fav.name)
                        } icon: {
                            Image(systemName: favoriteSymbol(fav.name))
                        }
                        .tag(SidebarItem.favorite(fav.id))
                        .contextMenu {
                            Button("사이드바에서 제거") { model.removeFavorite(fav) }
                        }
                    }
                }
            }

            Section("위치") {
                if devices.devices.isEmpty {
                    Label("연결된 기기 없음", systemImage: "cable.connector.slash")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
                ForEach(devices.devices) { entry in
                    DeviceSidebarRows(entry: entry)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func favoriteSymbol(_ name: String) -> String {
        switch name.lowercased() {
        case "download", "downloads": "arrow.down.circle"
        case "dcim", "camera", "pictures", "screenshots": "photo"
        case "movies": "film"
        case "music": "music.note"
        case "documents": "doc"
        default: "folder"
        }
    }
}

struct DeviceSidebarRows: View {
    @ObservedObject var entry: DeviceEntry
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        // Device header row (not selectable) with Finder-style eject button.
        HStack(spacing: 6) {
            Label(entry.name, systemImage: entry.symbolName)
                .lineLimit(1)
            Spacer(minLength: 4)
            statusIcon
            Button { devices.eject(entry) } label: {
                Image(systemName: "eject.fill")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("“\(entry.name)” 연결 해제")
        }
        .selectionDisabled()
        .contextMenu {
            if let path = entry.mountPath {
                Button("Finder에서 열기") { FinderMount.reveal(path) }
            } else {
                Button("Finder에 연결") { Task { await entry.mountInFinder() } }
            }
            Divider()
            Button("연결 해제") { devices.eject(entry) }
            Button("다시 연결") { devices.retry(entry) }
            if let info = entry.info {
                Divider()
                Text("\(info.manufacturer) \(info.model)")
                if !info.deviceVersion.isEmpty { Text("버전 \(info.deviceVersion)") }
            }
        }

        ForEach(entry.storages) { storage in
            StorageRow(storage: storage)
                .padding(.leading, 14)
                .tag(SidebarItem.storage(device: entry.id, storage: storage.id))
                .mtpDropTarget(isTargeted: nil) { urls in
                    // Drop on a storage: upload to its root.
                    if model.location?.deviceID != entry.id || model.location?.storageID != storage.id {
                        model.open(device: entry, storage: storage)
                    }
                    return DragDrop.handleDrop(urls, into: nil, model: model)
                }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch entry.state {
        case .connecting:
            ProgressView().controlSize(.mini)
        case .needsUnlock:
            Image(systemName: "lock.fill").foregroundStyle(.orange).font(.caption)
                .help("휴대폰 잠금을 해제하고 파일 액세스를 허용하세요")
        case .failed(let msg):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).font(.caption)
                .help(msg)
        case .ready:
            EmptyView()
        }
    }
}

struct StorageRow: View {
    let storage: MTPStorage

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(storage.displayName).lineLimit(1)
                if storage.capacity > 0 {
                    CapacityBar(used: storage.capacity - min(storage.freeSpace, storage.capacity),
                                total: storage.capacity)
                        .frame(height: 3)
                        .padding(.trailing, 4)
                }
            }
        } icon: {
            Image(systemName: FileIcons.symbol(for: storage))
        }
        .help("\(Formatters.size(storage.freeSpace)) 사용 가능 / 전체 \(Formatters.size(storage.capacity))")
    }
}

struct CapacityBar: View {
    let used: UInt64
    let total: UInt64

    var body: some View {
        GeometryReader { geo in
            let f = total > 0 ? CGFloat(Double(used) / Double(total)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(f > 0.9 ? Color.red : Color.accentColor)
                    .frame(width: max(2, geo.size.width * f))
            }
        }
    }
}
