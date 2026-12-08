import Foundation
import SwiftUI
import MTPKit

/// One connected phone / camera.
@MainActor
final class DeviceEntry: ObservableObject, Identifiable {
    enum State: Equatable {
        case connecting
        case ready
        case needsUnlock          // session open but no storage visible yet (locked / not allowed)
        case failed(String)
    }

    let id: String
    let candidate: MTPDeviceCandidate
    let device: MTPDevice
    @Published var state: State = .connecting
    @Published var info: MTPDeviceInfo?
    @Published var storages: [MTPStorage] = []
    /// Where the device is mounted in Finder (WebDAV), if it is.
    @Published var mountPath: String?
    private var dav: DAVServer?
    private var mounting = false

    init(candidate: MTPDeviceCandidate) {
        self.id = candidate.id
        self.candidate = candidate
        self.device = MTPDevice(candidate: candidate)
    }

    var name: String {
        if let f = info?.friendlyName, !f.isEmpty { return f }
        if let m = info?.model, !m.isEmpty { return m.replacingOccurrences(of: "_", with: " ") }
        return candidate.displayName
    }

    var serial: String {
        if let s = info?.serial, !s.isEmpty { return s }
        return candidate.serial.isEmpty ? id : candidate.serial
    }

    var symbolName: String {
        let n = (info?.manufacturer ?? candidate.manufacturer).lowercased()
        if n.contains("canon") || n.contains("nikon") || n.contains("sony") || n.contains("fuji") { return "camera" }
        return "smartphone"
    }

    func connect() async {
        state = .connecting
        do {
            info = try await device.connect()
            await refreshStorages()
        } catch {
            MTPLog.log("connect error: \(error)")
            state = .failed(error.localizedDescription)
        }
    }

    func refreshStorages() async {
        do {
            let s = try await device.storages()
            MTPLog.log("storages: \(s.map { "\($0.displayName) 0x\(String($0.id, radix: 16))" })")
            storages = s
            state = s.isEmpty ? .needsUnlock : .ready
            if !s.isEmpty && SelfTest.enabled { Task { await SelfTest.run(self) } }
            if let dav { await dav.update(storages: s) }
            if !s.isEmpty && FinderMount.enabled && dav == nil { await mountInFinder() }
        } catch {
            MTPLog.log("storages error: \(error)")
            if case .ready = state { return }
            state = .needsUnlock
        }
    }

    func storage(_ id: UInt32) -> MTPStorage? { storages.first { $0.id == id } }

    func disconnect() async {
        await unmountFromFinder()
        await device.disconnect()
    }

    var volumeName: String {
        name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    func mountInFinder() async {
        guard dav == nil, !mounting, !storages.isEmpty else { return }
        mounting = true
        defer { mounting = false }
        let server = DAVServer(device: device, volumeName: volumeName, storages: storages)
        do {
            let port = try await server.start()
            dav = server
            let url = await server.mountURL
            MTPLog.log("finder: WebDAV on port \(port), mounting \(url)")
            mountPath = await FinderMount.mount(url: url, name: volumeName)
            MTPLog.log("finder: mounted at \(mountPath ?? "(failed)")")
        } catch {
            MTPLog.log("finder: server failed \(error)")
        }
    }

    func unmountFromFinder() async {
        if let p = mountPath { FinderMount.unmount(p) }
        mountPath = nil
        if let d = dav { await d.stop() }
        dav = nil
    }

    /// For app termination (synchronous).
    func forceUnmount() {
        if let p = mountPath { FinderMount.forceUnmount(p) }
        mountPath = nil
    }
}

/// Watches the USB bus and keeps a list of connected MTP devices.
@MainActor
final class DeviceManager: ObservableObject {
    static let shared = DeviceManager()

    @Published private(set) var devices: [DeviceEntry] = []
    /// Devices the user ejected; ignored until they are unplugged.
    private var ejected = Set<String>()
    private var timer: Timer?
    private var scanning = false
    private var tick = 0

    private init() {
        start()
    }

    func start() {
        guard timer == nil else { return }
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.scan() }
        }
    }

    func entry(_ id: String?) -> DeviceEntry? {
        guard let id else { return nil }
        return devices.first { $0.id == id }
    }

    func scan() {
        guard !scanning else { return }
        scanning = true
        tick += 1
        Task.detached(priority: .utility) {
            let found = USBScanner.scan()
            await MainActor.run { self.apply(found) }
        }
    }

    private func apply(_ found: [MTPDeviceCandidate]) {
        scanning = false
        let ids = Set(found.map(\.id))
        ejected = ejected.intersection(ids)

        // Removed
        let gone = devices.filter { !ids.contains($0.id) }
        if !gone.isEmpty {
            devices.removeAll { !ids.contains($0.id) }
            for g in gone { Task { await g.disconnect() } }
        }
        // Added
        for c in found where !devices.contains(where: { $0.id == c.id }) && !ejected.contains(c.id) {
            let e = DeviceEntry(candidate: c)
            devices.append(e)
            Task { await e.connect() }
        }
        // Waiting for the user to unlock / allow access: retry storages every ~3 s.
        if tick % 2 == 0 {
            for d in devices where d.state == .needsUnlock {
                Task { await d.refreshStorages() }
            }
        }
    }

    func eject(_ entry: DeviceEntry) {
        ejected.insert(entry.id)
        devices.removeAll { $0.id == entry.id }
        Task { await entry.disconnect() }
    }

    func retry(_ entry: DeviceEntry) {
        Task {
            await entry.disconnect()
            await entry.connect()
        }
    }
}
