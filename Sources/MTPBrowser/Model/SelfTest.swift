import Foundation
import MTPKit

/// Round-trip transfer test, enabled with MTP_SELFTEST=1 (logs to MTP_LOG).
/// Creates Download/MTPBrowser_selftest on the device, uploads files of tricky sizes,
/// downloads them back, compares, then deletes the folder.
@MainActor
enum SelfTest {
    static var enabled: Bool { ProcessInfo.processInfo.environment["MTP_SELFTEST"] == "1" }
    private static var ran = Set<String>()

    static func run(_ entry: DeviceEntry) async {
        guard enabled, !ran.contains(entry.id), let storage = entry.storages.first else { return }
        ran.insert(entry.id)
        let dev = entry.device
        let fm = FileManager.default
        let tmp = FileOps.newTempFolder()
        MTPLog.log("SELFTEST start")
        do {
            let root = try await dev.list(storage: storage.id, parent: MTPDevice.rootHandle)
            guard let download = root.first(where: { $0.isFolder && $0.name.lowercased() == "download" }) else {
                MTPLog.log("SELFTEST: no Download folder"); return
            }
            let kids = try await dev.list(storage: storage.id, parent: download.handle)
            for old in kids where old.name == "MTPBrowser_selftest" { try? await dev.delete(old.handle) }
            let folder = try await dev.createFolder(name: "MTPBrowser_selftest", storage: storage.id, parent: download.handle)

            let sizes = [0, 1, 500, 511, 512, 1000, 524_276, 524_288, 524_300, 1_048_564, 3_000_001, 5_500_000]
            for size in sizes {
                var bytes = [UInt8](repeating: 0, count: size)
                var x: UInt32 = 0x1234_5678 &+ UInt32(size)
                for i in 0..<size { x = x &* 1_664_525 &+ 1_013_904_223; bytes[i] = UInt8(truncatingIfNeeded: x >> 24) }
                let src = tmp.appendingPathComponent("up_\(size).bin")
                try Data(bytes).write(to: src)
                let obj = try await dev.upload(file: src, name: "t_\(size).bin", storage: storage.id, parent: folder.handle)
                let info = try await dev.objectInfo(obj.handle)
                let back = tmp.appendingPathComponent("down_\(size).bin")
                try await dev.download(obj.handle, size: info.size, to: back)
                let got = [UInt8]((try? Data(contentsOf: back)) ?? Data())
                var firstDiff = -1
                for i in 0..<min(got.count, bytes.count) where got[i] != bytes[i] { firstDiff = i; break }
                let ok = got == bytes
                MTPLog.log("SELFTEST size=\(size) deviceSize=\(info.size) downloaded=\(got.count) \(ok ? "OK" : "MISMATCH firstDiff=\(firstDiff)")")
                if !ok, firstDiff >= 0 {
                    let a = bytes[firstDiff..<min(bytes.count, firstDiff + 16)].map { String(format: "%02x", $0) }.joined()
                    let b = got[firstDiff..<min(got.count, firstDiff + 16)].map { String(format: "%02x", $0) }.joined()
                    MTPLog.log("  expected \(a)\n  got      \(b)")
                    // Where does the downloaded chunk come from in the source?
                    if got.count >= firstDiff + 16 {
                        let needle = Array(got[firstDiff..<firstDiff + 16])
                        var at = -1
                        if bytes.count >= 16 {
                            for j in 0...(bytes.count - 16) where bytes[j] == needle[0] && Array(bytes[j..<j + 16]) == needle { at = j; break }
                        }
                        MTPLog.log("  got-bytes found in source at \(at)")
                    }
                }
            }
            try? await dev.delete(folder.handle)
            try? fm.removeItem(at: tmp)
            MTPLog.log("SELFTEST done")
        } catch {
            MTPLog.log("SELFTEST error: \(error)")
        }
    }
}
