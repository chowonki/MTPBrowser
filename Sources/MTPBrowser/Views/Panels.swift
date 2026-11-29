import SwiftUI
import AppKit
import MTPKit

// MARK: - Empty / connection states

struct EmptyStateView: View {
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        Group {
            if let entry = devices.devices.first {
                DeviceStateView(entry: entry)
            } else {
                ContentUnavailableView {
                    Label("연결된 기기 없음", systemImage: "cable.connector")
                } description: {
                    VStack(spacing: 6) {
                        Text("Android 휴대폰이나 카메라를 USB 케이블로 연결하세요.")
                        Text("휴대폰 알림에서 USB 사용 용도를 ‘파일 전송’으로 바꾸면 여기에 나타납니다.")
                    }
                } actions: {
                    Button("다시 검색") { devices.scan() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

struct DeviceStateView: View {
    @ObservedObject var entry: DeviceEntry
    @EnvironmentObject var model: BrowserModel
    @EnvironmentObject var devices: DeviceManager

    var body: some View {
        Group {
            switch entry.state {
            case .connecting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("“\(entry.name)”에 연결하는 중…").foregroundStyle(.secondary)
                }
            case .needsUnlock:
                ContentUnavailableView {
                    Label("휴대폰에서 허용이 필요합니다", systemImage: "lock.iphone")
                } description: {
                    Text("휴대폰 잠금을 해제한 뒤 ‘휴대전화 데이터 액세스 허용’ 창에서 ‘허용’을 누르세요. USB 용도가 ‘파일 전송’인지도 확인하세요.")
                } actions: {
                    Button("다시 시도") { Task { await entry.refreshStorages() } }
                }
            case .failed(let msg):
                ContentUnavailableView {
                    Label("연결할 수 없습니다", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(msg)
                } actions: {
                    Button("다시 연결") { devices.retry(entry) }
                }
            case .ready:
                ProgressView()
            }
        }
        .onAppear { model.autoOpenFirst() }
        .onChange(of: entry.storages) { _, _ in model.autoOpenFirst() }
    }
}

// MARK: - Get Info

struct InfoSheet: View {
    let object: MTPObject
    @EnvironmentObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                FileThumbnail(object: object, size: 56).frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(object.name).font(.headline).textSelection(.enabled)
                    Text(Formatters.size(of: object)).foregroundStyle(.secondary)
                }
            }
            Divider()
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 7) {
                row("종류", object.kindName)
                if !object.isFolder {
                    row("크기", "\(Formatters.bytesDetail(object.size)) (\(Formatters.size(object.size)))")
                }
                row("위치", locationText)
                row("생성일", Formatters.longDate(object.created))
                row("수정일", Formatters.longDate(object.modified))
                if object.imageWidth > 0 { row("해상도", "\(object.imageWidth) × \(object.imageHeight)") }
                if let e = model.entry { row("기기", e.name) }
                row("객체 핸들", String(format: "0x%08X", object.handle))
            }
            .font(.callout)
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var locationText: String {
        guard let l = model.location else { return "" }
        return l.path.map(\.name).joined(separator: " › ")
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label + ":").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled)
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage("downloadFolder") private var downloadFolder = ""
    @AppStorage("revealAfterDownload") private var revealAfterDownload = true
    @AppStorage("showHidden") private var showHidden = false
    @AppStorage("foldersFirst") private var foldersFirst = true
    @AppStorage("confirmDelete") private var confirmDelete = true
    @AppStorage("finderMount") private var finderMount = true

    var body: some View {
        TabView {
            Form {
                LabeledContent("다운로드 위치") {
                    HStack {
                        Text(AppSettings.downloadFolder.path(percentEncoded: false))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("변경…") { chooseFolder() }
                    }
                }
                Toggle("다운로드 후 Finder에서 보기", isOn: $revealAfterDownload)
                Divider()
                Toggle("숨김 파일 보기 (‘.’으로 시작하는 항목)", isOn: $showHidden)
                Toggle("폴더를 항상 위에 표시", isOn: $foldersFirst)
                Toggle("삭제 전에 확인", isOn: $confirmDelete)
                Toggle("연결한 기기를 Finder에 드라이브로 표시", isOn: $finderMount)
            }
            .padding(20)
            .tabItem { Label("일반", systemImage: "gearshape") }

            VStack(alignment: .leading, spacing: 10) {
                Text("MTP 브라우저").font(.title2.bold())
                Text("Android 휴대폰·카메라의 파일을 Finder처럼 탐색합니다 (MTP/PTP over USB).")
                Text("연결이 안 되면: 휴대폰 USB 용도를 ‘파일 전송’으로 바꾸고, 사진·이미지 캡처·Android File Transfer 앱을 종료하세요. 이 앱은 macOS 카메라 데몬(ptpcamerad)이 기기를 잡고 있으면 자동으로 종료합니다.")
                    .foregroundStyle(.secondary)
                Divider()
                Text("libusb 1.0.27 (LGPL-2.1)을 포함합니다.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
            .tabItem { Label("정보", systemImage: "info.circle") }
        }
        .frame(width: 520, height: 300)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "선택"
        if p.runModal() == .OK, let u = p.url { downloadFolder = u.path }
    }
}
