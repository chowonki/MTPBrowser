import SwiftUI
import AppKit
import MTPKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Running from `swift run` / a bare executable: make sure we behave like a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Unmount the Finder drives *before* quitting, asynchronously: the volumes are served by this
    /// very process, so a blocking unmount on the main thread would wait on itself.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let paths = MainActor.assumeIsolated { DeviceManager.shared.devices.compactMap(\.mountPath) }
        guard !paths.isEmpty else { return .terminateNow }
        let group = DispatchGroup()
        for p in paths {
            group.enter()
            FileManager.default.unmountVolume(at: URL(fileURLWithPath: p), options: [.withoutUI]) { _ in group.leave() }
        }
        DispatchQueue.global().async {
            _ = group.wait(timeout: .now() + 5)
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("MTPBrowser"))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct MTPBrowserApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var devices = DeviceManager.shared
    @StateObject private var transfers = TransferManager.shared

    var body: some Scene {
        WindowGroup("MTP 브라우저", id: "browser") {
            BrowserWindow()
                .environmentObject(devices)
                .environmentObject(transfers)
        }
        .defaultSize(width: 1080, height: 680)
                .commands { BrowserCommands() }

        Settings {
            SettingsView()
        }
    }
}

/// Owns one BrowserModel per window.
struct BrowserWindow: View {
    @StateObject private var model = BrowserModel()

    var body: some View {
        ContentView()
            .environmentObject(model)
            .focusedSceneObject(model)
    }
}

struct BrowserCommands: Commands {
    @FocusedObject var model: BrowserModel?
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showPathBar") private var showPathBar = false
    @AppStorage("showStatusBar") private var showStatusBar = false

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("새로운 브라우저 윈도우") { openWindow(id: "browser") }
                .keyboardShortcut("n")
            Button("새로운 폴더") { model?.beginNewFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model?.location == nil)
            Divider()
            Button("열기") { model?.openSelection() }
                .keyboardShortcut(.downArrow)
                .disabled(model?.selection.isEmpty ?? true)
            Button("Mac으로 다운로드") { if let m = model { m.download(m.selectedItems) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(model?.selection.isEmpty ?? true)
            Button("다른 위치로 다운로드…") { if let m = model { m.downloadWithPanel(m.selectedItems) } }
                .disabled(model?.selection.isEmpty ?? true)
            Button("Mac에서 올리기…") { model?.uploadWithPanel() }
                .keyboardShortcut("u")
                .disabled(model?.location == nil)
            Divider()
            Button("정보 가져오기") { model?.infoTarget = model?.selectedItems.first }
                .keyboardShortcut("i")
                .disabled(model?.selection.count != 1)
            Button("이름 변경") { model?.beginRename() }
                .disabled(model?.selection.count != 1)
            Button("삭제…") { model?.requestDelete() }
                .keyboardShortcut(.delete)
                .disabled(model?.selection.isEmpty ?? true)
        }

        CommandGroup(after: .textEditing) {
            Button("찾기") { model?.searchExpanded = true }
                .keyboardShortcut("f")
                .disabled(model?.location == nil)
        }

        CommandGroup(after: .pasteboard) {
            Button("전체 선택") { model?.selectAll() }
                .keyboardShortcut("a")
                .disabled(model?.location == nil)
        }

        CommandGroup(before: .toolbar) {
            ForEach(Array(ViewMode.allCases.enumerated()), id: \.element) { i, mode in
                Button("\(mode.title)으로 보기") { model?.viewMode = mode }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
            }
            Button("훑어보기") { model?.quickLook() }
                .keyboardShortcut("y")
            Divider()
            Button(showPathBar ? "경로 막대 가리기" : "경로 막대 보기") { showPathBar.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button(showStatusBar ? "상태 막대 가리기" : "상태 막대 보기") { showStatusBar.toggle() }
                .keyboardShortcut("/")
            Divider()
        }

        CommandMenu("이동") {
            Button("뒤로") { model?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(model?.canGoBack ?? false))
            Button("앞으로") { model?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(model?.canGoForward ?? false))
            Button("상위 폴더") { model?.goUp() }
                .keyboardShortcut(.upArrow)
                .disabled(!(model?.canGoUp ?? false))
            Divider()
            Button("새로고침") { model?.refresh() }
                .keyboardShortcut("r")
        }
    }
}
