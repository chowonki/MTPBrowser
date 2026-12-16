import SwiftUI
import AppKit
import MTPKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Running from `swift run` / a bare executable: make sure we behave like a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated {
            // Only when no other copy is running: its spool files are in the same folder.
            if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count <= 1 {
                DAVServer.removeLeftovers()
            }
            _ = DeviceManager.shared
            CopyProgressController.shared.start()
            BrowserRegistry.shared.newWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { BrowserRegistry.shared.ensureWindow() } }
        return true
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
        // Browser windows are AppKit (Finder-style toolbar); see BrowserWindowController.
        Settings {
            SettingsView()
        }
        .commands { BrowserCommands() }
    }
}

struct BrowserCommands: Commands {
    @ObservedObject var registry = BrowserRegistry.shared
    @AppStorage("showPathBar") private var showPathBar = false
    @AppStorage("showStatusBar") private var showStatusBar = false
    private var model: BrowserModel? { registry.current }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("새로운 브라우저 윈도우") { registry.newWindow() }
                .keyboardShortcut("n")
            Button("새로운 탭") { registry.newTab() }
                .keyboardShortcut("t")
            Button("새로운 폴더") { model?.beginNewFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            Button("열기") { model?.openSelection() }
                .keyboardShortcut(.downArrow)
            Button("Mac으로 다운로드") { if let m = model { m.download(m.selectedItems) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button("다른 위치로 다운로드…") { if let m = model { m.downloadWithPanel(m.selectedItems) } }
            Button("Mac에서 올리기…") { model?.uploadWithPanel() }
                .keyboardShortcut("u")
            Divider()
            Button("정보 가져오기") { model?.infoTarget = model?.selectedItems.first }
                .keyboardShortcut("i")
            Button("이름 변경") { model?.beginRename() }
            Button("삭제…") { model?.requestDelete() }
                .keyboardShortcut(.delete)
        }

        CommandGroup(after: .textEditing) {
            Button("찾기") { NotificationCenter.default.post(name: .mtpFocusSearch, object: nil) }
                .keyboardShortcut("f")
        }

        // Finder's 편집 menu. While a text field is being edited (search, rename) the commands go to it.
        CommandGroup(replacing: .pasteboard) {
            Button("오려두기") { sendToText(#selector(NSText.cut(_:))) }
                .keyboardShortcut("x")
            Button("복사하기") {
                if !sendToText(#selector(NSText.copy(_:))) { model?.copyItems() }
            }
            .keyboardShortcut("c")
            Button("붙여넣기") {
                if !sendToText(#selector(NSText.paste(_:))) { model?.paste() }
            }
            .keyboardShortcut("v")
            Button("여기로 항목 이동") { model?.moveCopiedHere() }
                .keyboardShortcut("v", modifiers: [.command, .option])
            Button("모두 선택") {
                if !sendToText(#selector(NSText.selectAll(_:))) { model?.selectAll() }
            }
            .keyboardShortcut("a")
        }

        CommandGroup(before: .toolbar) {
            ForEach(Array(ViewMode.allCases.enumerated()), id: \.element) { i, mode in
                Button(mode.title) { model?.viewMode = mode }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")))
            }
            Button("훑어보기") { model?.quickLook() }
                .keyboardShortcut("y")
            Divider()
            if let model {
                IconArrangeMenuItems(model: model)
                Divider()
            }
            Button(showPathBar ? "경로 막대 가리기" : "경로 막대 보기") { showPathBar.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button(showStatusBar ? "상태 막대 가리기" : "상태 막대 보기") { showStatusBar.toggle() }
                .keyboardShortcut("/")
            Divider()
        }

        CommandMenu("이동") {
            Button("뒤로") { model?.goBack() }
                .keyboardShortcut("[")
            Button("앞으로") { model?.goForward() }
                .keyboardShortcut("]")
            Button("상위 폴더") { model?.goUp() }
                .keyboardShortcut(.upArrow)
            Divider()
            Button("새로고침") { model?.refresh() }
                .keyboardShortcut("r")
        }
    }
}

/// Sends an edit action to the focused text field, if one is being edited. Returns whether it did.
@MainActor @discardableResult
private func sendToText(_ action: Selector) -> Bool {
    guard let w = NSApp.keyWindow, let tv = w.firstResponder as? NSTextView,
          tv.isFieldEditor || tv.isEditable else { return false }
    return NSApp.sendAction(action, to: tv, from: nil)
}
