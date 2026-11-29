import Foundation
import AppKit
import NetFS
import MTPKit

/// Mounts/unmounts the device's local WebDAV server as a Finder volume.
enum FinderMount {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "finderMount") as? Bool ?? true }

    /// Returns the mount point (e.g. /Volumes/SM-S948N) or nil.
    static func mount(url: URL) async -> String? {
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
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["unmount", "force", path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }
}
