import Foundation
import AppKit
import NetFS
import FSKit
import MTPKit

/// Mounts/unmounts the device's local WebDAV server as a Finder volume.
enum FinderMount {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "finderMount") as? Bool ?? true }

    /// Mounts with /sbin/mount_webdav directly (named volume, no NetFS round-trips);
    /// falls back to NetFS. Returns the mount point or nil.
    static func mount(url: URL, name: String) async -> String? {
        let start = Date()
        // A real local volume through the app's FSKit extension, when the user has enabled it.
        if let p = await mountFSKit(url: url, name: name) {
            MTPLog.log("FSKit mount ok in \(Int(Date().timeIntervalSince(start)))s")
            return p
        }
        if let p = await mountDirect(url: url, name: name) {
            MTPLog.log("mount_webdav ok in \(Int(Date().timeIntervalSince(start)))s")
            return p
        }
        MTPLog.log("mount_webdav failed, trying NetFS")
        return await mountNetFS(url: url)
    }

    static var mountRoot: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MTPBrowser/Volumes", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private static func mountDirect(url: URL, name: String) async -> String? {
        let dir = mountRoot.appendingPathComponent(name, isDirectory: true)
        // A stale mount from a crashed run would make the directory busy.
        if isMountPoint(dir.path) { forceUnmount(dir.path) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
                p.arguments = ["-S", "-v", name, url.absoluteString, dir.path]
                let err = Pipe()
                p.standardError = err
                p.standardOutput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: nil); return }
                p.waitUntilExit()
                let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if p.terminationStatus != 0 { MTPLog.log("mount_webdav exit \(p.terminationStatus): \(msg)") }
                cont.resume(returning: p.terminationStatus == 0 ? dir.path : nil)
            }
        }
    }

    /// The FSKit extension embedded in this app (`MTP Browser.app/Contents/Extensions`).
    static var hasFSKitExtension: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions/MTPFS.appex").path)
    }

    /// `mount -F -t mtpfs mtp://127.0.0.1:<port>/<name> <dir>`: the extension reads the phone through
    /// the same local server. Returns nil (and remembers why) when the extension is missing or off.
    private static func mountFSKit(url: URL, name: String) async -> String? {
        guard hasFSKitExtension, let host = url.host, let port = url.port else { return nil }
        let dir = mountRoot.appendingPathComponent(name, isDirectory: true)
        if isMountPoint(dir.path) { forceUnmount(dir.path) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")
        let resource = "mtp://\(host):\(port)/" + (name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)
        // Preferred: FSKit mounts it under /Volumes, so Finder lists it in the sidebar like a disk.
        if let rurl = URL(string: resource) {
            // A volume left mounted by a previous run (crash, forced quit) blocks a new mount of the
            // same phone with "file exists" (516); unmount it first.
            for stale in staleFSKitMounts() {
                let (st, out) = await run("/usr/sbin/diskutil", ["unmount", "force", stale])
                MTPLog.log("unmount stale \(stale): \(st) \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            let (path, err) = await mountInVolumes(rurl)
            if let path { return path }
            MTPLog.log("FSKit /Volumes mount failed: \(err)")
            if err.contains("disabled") || err.contains("not found") || err.contains("errorDomain error 2") {
                await MainActor.run { FSKitHint.showIfNeeded() }
                return nil
            }
        }
        // Without the mount entitlement: mount into our own folder (works, but Finder hides it).
        let (status, msg) = await run("/sbin/mount", ["-F", "-t", "mtpfs", resource, dir.path])
        guard status == 0, isMountPoint(dir.path) else {
            MTPLog.log("FSKit mount failed (\(status)): \(msg)")
            if msg.contains("disabled") || msg.contains("not found") {
                await MainActor.run { FSKitHint.showIfNeeded() }
            }
            return nil
        }
        return dir.path
    }

    static let fskitModuleID = "com.chowonki.MTPBrowser.mtpfs"

    /// Mount points of mtpfs volumes this app mounted earlier (their source is our Devices folder).
    static func staleFSKitMounts() -> [String] {
        var list: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&list, MNT_NOWAIT)
        var out: [String] = []
        for i in 0..<Int(n) {
            guard var m = list?[i] else { continue }
            let type = withUnsafeBytes(of: &m.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let from = withUnsafeBytes(of: &m.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let on = withUnsafeBytes(of: &m.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if type == "mtpfs", from.contains("/MTPBrowser/Devices/") { out.append(on) }
        }
        return out
    }

    private static func mountInVolumes(_ url: URL) async -> (String?, String) {
        guard #available(macOS 27.0, *), let port = url.port else { return (nil, "needs macOS 27") }
        // A path resource makes a *local* volume, which Finder lists in the sidebar (a URL resource
        // counts as a server). The extension reads the port and name from the path itself.
        let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        let devices = mountRoot.deletingLastPathComponent().appendingPathComponent("Devices/\(port)", isDirectory: true)
        try? FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
        let token = devices.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: token, withIntermediateDirectories: true)
        return await withCheckedContinuation { (cont: CheckedContinuation<(String?, String), Never>) in
            FSClient.shared.mountSingleVolume(resource: FSPathURLResource(url: token, writable: true), bundleID: fskitModuleID,
                                              options: []) { mountURL, error in
                cont.resume(returning: (mountURL?.path, error.map { "\($0)" } ?? "no mount path"))
            }
        }
    }

    private static func run(_ tool: String, _ args: [String]) async -> (Int32, String) {
        await withCheckedContinuation { (cont: CheckedContinuation<(Int32, String), Never>) in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: tool)
                p.arguments = args
                let out = Pipe()
                p.standardError = out
                p.standardOutput = out
                do { try p.run() } catch { cont.resume(returning: (-1, "\(error)")); return }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    static func isMountPoint(_ path: String) -> Bool {
        var a = statfs(), b = statfs()
        guard statfs(path, &a) == 0, statfs((path as NSString).deletingLastPathComponent, &b) == 0 else { return false }
        return a.f_fsid.val.0 != b.f_fsid.val.0 || a.f_fsid.val.1 != b.f_fsid.val.1
    }

    private static func mountNetFS(url: URL) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let open = NSMutableDictionary()
            open["UIOption"] = "NoUI"          // kNAUIOptionKey = kNAUIOptionNoUI
            open["Guest"] = true               // kNetFSUseGuestKey
            let mnt = NSMutableDictionary()
            mnt["AllowLoopback"] = true        // kNetFSAllowLoopbackKey
            var rid: AsyncRequestID?
            var done = false
            let r = NetFSMountURLAsync(url as CFURL, nil, nil, nil,
                                       open as CFMutableDictionary, mnt as CFMutableDictionary,
                                       &rid, DispatchQueue.main) { status, _, mountpoints in
                guard !done else { return }
                done = true
                let paths = (mountpoints as NSArray?) as? [String] ?? []
                if status != 0 { MTPLog.log("NetFS mount status \(status)") }
                cont.resume(returning: status == 0 ? paths.first : nil)
            }
            if r != 0 && !done {
                done = true
                MTPLog.log("NetFSMountURLAsync returned \(r)")
                cont.resume(returning: nil)
            }
        }
    }

    static func unmount(_ path: String) {
        FileManager.default.unmountVolume(at: URL(fileURLWithPath: path), options: [.withoutUI]) { error in
            if let error { MTPLog.log("unmount \(path) failed: \(error)") ; forceUnmount(path) }
        }
    }

    /// Synchronous, for app termination.
    static func forceUnmount(_ path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = ["-f", path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }
}

/// Tells the user, once, how to turn on the file system extension (macOS only lets them do it).
@MainActor
enum FSKitHint {
    static func showIfNeeded(force: Bool = false) {
        guard force || !UserDefaults.standard.bool(forKey: "fskitHintShown") else { return }
        UserDefaults.standard.set(true, forKey: "fskitHintShown")
        let a = NSAlert()
        a.messageText = "휴대폰을 일반 디스크처럼 연결하려면 파일 시스템 확장을 켜세요"
        a.informativeText = """
        지금은 네트워크 드라이브로 연결했어요. 확장을 켜면 Finder에서 일반 디스크처럼 보여요.

        1. 시스템 설정 › 일반 › 로그인 항목 및 확장 프로그램
        2. ‘확장 프로그램’에서 ‘카테고리별’을 누르고
        3. ‘파일 시스템 확장’ ⓘ에서 ‘MTP Browser’를 켜세요.

        켠 뒤 휴대폰을 다시 연결하면 적용돼요.
        """
        a.addButton(withTitle: "설정 열기")
        a.addButton(withTitle: "나중에")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if #available(macOS 27.0, *), FSClient.shared.openFileSystemExtensionsSettings() { return }
        if let u = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }
}
