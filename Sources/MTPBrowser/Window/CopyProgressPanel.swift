import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers
import MTPKit

/// Finder-style "복사" window: appears while transfers run, lists each one with a
/// progress bar and a stop button, and closes itself when everything is done.
@MainActor
final class CopyProgressController: NSObject, NSWindowDelegate {
    static let shared = CopyProgressController()

    private var panel: NSPanel?
    private var sub: AnyCancellable?
    private var pendingShow: Task<Void, Never>?
    private var pendingHide: Task<Void, Never>?
    /// User closed the window during this batch — don't pop it back up until the batch ends.
    private var dismissedForBatch = false

    func start() {
        guard sub == nil else { return }
        sub = TransferManager.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.update() }
            }
    }

    /// Bring the window up (e.g. from the toolbar), even after the user closed it.
    func show() {
        dismissedForBatch = false
        guard !TransferManager.shared.copyWindowItems.isEmpty else { return }
        present()
    }

    private func update() {
        let running = !TransferManager.shared.copyWindowItems.isEmpty
        if running {
            pendingHide?.cancel(); pendingHide = nil
            guard panel?.isVisible != true, pendingShow == nil, !dismissedForBatch else { return }
            // Like Finder, skip the window for copies that finish almost instantly.
            pendingShow = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self, !Task.isCancelled else { return }
                self.pendingShow = nil
                if !TransferManager.shared.copyWindowItems.isEmpty, !self.dismissedForBatch { self.present() }
            }
        } else {
            pendingShow?.cancel(); pendingShow = nil
            dismissedForBatch = false
            guard panel?.isVisible == true, pendingHide == nil else { return }
            pendingHide = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled else { return }
                self.pendingHide = nil
                if TransferManager.shared.copyWindowItems.isEmpty {
                    self.panel?.orderOut(nil)
                    MTPLog.log("copy window: closed")
                }
            }
        }
    }

    private func present() {
        let p = panel ?? makePanel()
        panel = p
        if !p.isVisible {
            if !p.setFrameUsingName("MTPCopyProgress") { p.center() }
        }
        p.orderFront(nil)
        MTPLog.log("copy window: shown (\(TransferManager.shared.copyWindowItems.count) item(s))")
    }

    private func makePanel() -> NSPanel {
        let host = NSHostingController(rootView: CopyProgressView())
        host.sizingOptions = [.preferredContentSize]
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 90),
                        styleMask: [.titled, .closable, .fullSizeContentView],
                        backing: .buffered, defer: false)
        p.title = "복사"
        p.contentViewController = host
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.fullScreenAuxiliary]
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.setFrameAutosaveName("MTPCopyProgress")
        p.delegate = self
        return p
    }

    func windowWillClose(_ notification: Notification) {
        if !TransferManager.shared.copyWindowItems.isEmpty { dismissedForBatch = true }
    }
}

// MARK: - Content

struct CopyProgressView: View {
    @ObservedObject private var transfers = TransferManager.shared

    var body: some View {
        let active = transfers.copyWindowItems
        VStack(spacing: 0) {
            ForEach(Array(active.enumerated()), id: \.element.id) { index, item in
                if index > 0 { Divider().padding(.horizontal, 20) }
                CopyProgressRow(item: item)
            }
        }
        .padding(.top, 28)          // room for the (transparent) title bar
        .padding(.bottom, 6)
        .frame(width: 460)
        .animation(.easeInOut(duration: 0.2), value: active.map(\.id))
    }
}

struct CopyProgressRow: View {
    @ObservedObject var item: TransferItem

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 5) {
                Text(headline)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if item.total > 0 && !item.onDevice {
                    ProgressView(value: item.fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            Button { item.cancel() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("중단")
            .accessibilityLabel("중단")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var isMany: Bool { item.filesTotal > 1 }

    private var headline: String {
        let what: String
        if let name = item.subject, !isMany { what = "“\(name)”을(를)" }
        else if item.filesTotal > 1 { what = "\(item.filesTotal)개 항목을" }
        else { return item.title + " 중…" }
        if item.destination.isEmpty { return "\(what) 복사 중…" }
        return "\(what) “\(item.destination)”(으)로 복사 중…"
    }

    private var detail: String {
        if item.onDevice {
            var s = "휴대폰에서 복사 중"
            if item.filesTotal > 0 { s += " (\(min(item.filesDone + 1, item.filesTotal))/\(item.filesTotal))" }
            if !item.currentFile.isEmpty { s += " — \(item.currentFile)" }
            return s
        }
        guard item.total > 0 else { return "복사 준비 중…" }
        var s = "\(Formatters.size(item.total)) 중 \(Formatters.size(item.done))"
        if isMany { s += " (\(min(item.filesDone + 1, item.filesTotal))/\(item.filesTotal))" }
        s += " — " + remaining
        return s
    }

    private var remaining: String {
        let secs = Date().timeIntervalSince(item.started)
        guard secs > 1.5, item.done > 0, item.total > item.done else { return "남은 시간 계산 중…" }
        let rate = Double(item.done) / secs
        let left = Double(item.total - item.done) / rate
        switch left {
        case ..<5: return "몇 초 남음"
        case ..<60: return "약 \(Int(left.rounded(.up)))초 남음"
        case ..<3600: return "약 \(Int((left / 60).rounded(.up)))분 남음"
        default:
            let h = Int(left / 3600), m = Int((left.truncatingRemainder(dividingBy: 3600) / 60).rounded())
            return m > 0 ? "약 \(h)시간 \(m)분 남음" : "약 \(h)시간 남음"
        }
    }

    private var icon: NSImage {
        let name = item.subject ?? ""
        if isMany || name.isEmpty { return NSWorkspace.shared.icon(for: .folder) }
        let ext = (name as NSString).pathExtension
        if ext.isEmpty { return NSWorkspace.shared.icon(for: .folder) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
    }
}
