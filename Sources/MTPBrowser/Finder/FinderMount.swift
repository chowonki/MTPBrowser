import Foundation
import AppKit
import NetFS
import MTPKit

/// Mounts/unmounts the device's local WebDAV server as a Finder volume.
enum FinderMount {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "finderMount") as? Bool ?? true }

    /// Mounts with /sbin/mount_webdav directly (named volume, no NetFS round-trips);
    /// falls back to NetFS. Returns the mount point or nil.
    static func mount(url: URL, name: String) async -> String? {
        let start = Date()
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
