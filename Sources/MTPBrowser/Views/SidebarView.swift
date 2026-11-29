import SwiftUI
import MTPKit

/// Finder 27 sidebar: “즐겨찾기” (pinned device folders) and “위치” (connected devices / storages,
/// each with an eject button). The system draws it as the floating glass panel.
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
                        Label(fav.name, systemImage: favoriteSymbol(fav.name))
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

/// A device with one storage is a single row (like a volume in Finder);
/// with several, the device row is followed by one row per storage.
struct DeviceSidebarRows: View {
    @ObservedObject var entry: DeviceEntry
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        if entry.storages.count == 1, let s = entry.storages.first {
            row(title: entry.name, symbol: entry.symbolName, storage: s, eject: true)
        } else {
            HStack(spacing: 6) {
                Label(entry.name, systemImage: entry.symbolName).lineLimit(1)
                Spacer(minLength: 4)
                statusIcon
                ejectButton
            }
            .selectionDisabled()
            .contextMenu { deviceMenu }

            ForEach(entry.storages) { s in
                row(title: s.displayName, symbol: FileIcons.symbol(for: s), storage: s, eject: false)
                    .padding(.leading, 12)
            }
        }
    }

    private func row(title: String, symbol: String, storage: MTPStorage, eject: Bool) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: symbol).lineLimit(1)
            Spacer(minLength: 4)
            if eject {
                statusIcon
                ejectButton
            }
        }
        .tag(SidebarItem.storage(device: entry.id, storage: storage.id))
        .help(storage.capacity > 0
              ? "\(storage.displayName) · \(Formatters.size(storage.freeSpace)) 사용 가능 / 전체 \(Formatters.size(storage.capacity))"
              : storage.displayName)
        .contextMenu { deviceMenu }
        .mtpDropTarget(isTargeted: nil) { urls in
            // Drop on a storage: upload to its root.
            if model.location?.deviceID != entry.id || model.location?.storageID != storage.id {
                model.open(device: entry, storage: storage)
            }
            return DragDrop.handleDrop(urls, into: nil, model: model)
        }
    }

    private var ejectButton: some View {
        Button { devices.eject(entry) } label: {
            Image(systemName: "eject")
                .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("“\(entry.name)” 연결 해제")
    }

    @ViewBuilder
    private var deviceMenu: some View {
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

    @ViewBuilder
    private var statusIcon: some View {
        switch entry.state {
        case .connecting:
            ProgressView().controlSize(.mini)
        case .needsUnlock:
            Image(systemName: "lock").foregroundStyle(.orange).font(.caption)
                .help("휴대폰 잠금을 해제하고 파일 액세스를 허용하세요")
        case .failed(let msg):
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.yellow).font(.caption)
                .help(msg)
        case .ready:
            EmptyView()
        }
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
