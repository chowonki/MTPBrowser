import SwiftUI
import AppKit
import MTPKit

/// Finder path bar (보기 › 경로 막대 보기).
struct PathBar: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        if let loc = model.location {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    if let e = model.entry {
                        Label(e.name, systemImage: e.symbolName)
                            .labelStyle(PathLabelStyle())
                            .foregroundStyle(.secondary)
                        chevron
                    }
                    ForEach(Array(loc.path.enumerated()), id: \.offset) { i, f in
                        Button { model.goToPathIndex(i) } label: {
                            HStack(spacing: 4) {
                                if i == 0 {
                                    Image(systemName: model.storage.map(FileIcons.symbol(for:)) ?? "internaldrive")
                                        .font(.system(size: 10))
                                } else {
                                    Image(nsImage: FileIcons.folderIcon(named: f.name))
                                        .resizable().frame(width: 13, height: 13)
                                }
                                Text(f.name).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(i == loc.path.count - 1 ? .primary : .secondary)
                        .onDrop(of: DragDrop.acceptedTypes, isTargeted: nil) { providers in
                            // Dropping on a path segment uploads/moves into that folder.
                            guard i < loc.path.count - 1 else { return DragDrop.handleDrop(providers, into: nil, model: model) }
                            let target = MTPObject(handle: f.handle, storageID: loc.storageID, parent: 0,
                                                   name: f.name, format: MTPFormat.association, size: 0)
                            return DragDrop.handleDrop(providers, into: f.handle == MTPDevice.rootHandle ? nil : target, model: model)
                        }
                        if i < loc.path.count - 1 { chevron }
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10)
            }
            .frame(height: 24)
            .background(.bar)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 3)
    }
}

private struct PathLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 10))
            configuration.title
        }
    }
}

/// Finder status bar (항목 수, 사용 가능 공간, 아이콘 크기 슬라이더).
struct StatusBar: View {
    @EnvironmentObject var model: BrowserModel

    var body: some View {
        ZStack {
            Text(model.statusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack {
                if model.isLoading {
                    ProgressView().controlSize(.mini).padding(.leading, 10)
                }
                Spacer()
                if model.viewMode == .icons {
                    Slider(value: $model.iconSize, in: 32...160)
                        .controlSize(.mini)
                        .frame(width: 90)
                        .padding(.trailing, 12)
                        .help("아이콘 크기")
                }
            }
        }
        .frame(height: 24)
        .background(.bar)
    }
}

// MARK: - Transfers

struct TransfersToolbarIcon: View {
    @EnvironmentObject var transfers: TransferManager

    var body: some View {
        let active = !transfers.active.isEmpty
        ZStack {
            if active {
                Circle().stroke(.quaternary, lineWidth: 2.2)
                Circle().trim(from: 0, to: max(0.03, transfers.overallFraction))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.up.arrow.down").font(.system(size: 8, weight: .bold))
            } else {
                Image(systemName: "arrow.up.arrow.down.circle")
            }
        }
        .frame(width: 18, height: 18)
    }
}

struct TransfersView: View {
    @EnvironmentObject var transfers: TransferManager

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("전송").font(.headline)
                Spacer()
                Button("지우기") { transfers.clearFinished() }
                    .disabled(transfers.items.allSatisfy(\.isActive))
            }
            .padding(12)
            Divider()
            if transfers.items.isEmpty {
                Text("전송 기록 없음")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(transfers.items) { item in
                            TransferRow(item: item)
                            Divider().padding(.leading, 48)
                        }
                    }
                }
                .frame(maxHeight: 360)
            }
        }
        .frame(width: 380)
    }
}

struct TransferRow: View {
    @ObservedObject var item: TransferItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.kind == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .font(.title2)
                .foregroundStyle(item.kind == .download ? Color.accentColor : Color.green)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).lineLimit(1).truncationMode(.middle)
                if item.isActive {
                    ProgressView(value: item.fraction).controlSize(.small)
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(item.status == .finished || item.isActive ? Color.secondary : Color.red)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if item.isActive {
                Button { item.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("취소")
            } else if let url = item.localURL, item.status == .finished {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Image(systemName: "magnifyingglass.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Finder에서 보기")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var subtitle: String {
        var s = item.detail
        if item.isActive && item.filesTotal > 1 {
            s += " · \(item.filesDone + 1)/\(item.filesTotal) \(item.currentFile)"
        }
        return s
    }
}
