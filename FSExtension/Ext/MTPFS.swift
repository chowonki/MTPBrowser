import Foundation
import FSKit
import os

private let log = Logger(subsystem: "com.chowonki.MTPBrowser.mtpfs", category: "fs")

@main
struct MTPFSExtension: UnaryFileSystemExtension {
    let fileSystem = MTPFileSystem()
}

/// Feasibility spike: an in-memory volume with one file, mounted from an `mtp://` URL.
final class MTPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    func probeResource(resource: FSResource, replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        log.info("probe \(String(describing: resource), privacy: .public)")
        let id = FSContainerIdentifier(uuid: UUID(uuidString: "6E7A5C1E-0000-4000-8000-000000000001")!)
        replyHandler(.usable(name: "MTP", containerID: id), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping (FSVolume?, (any Error)?) -> Void) {
        log.info("load \(String(describing: resource), privacy: .public)")
        containerStatus = .ready
        replyHandler(MemoryVolume(), nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        log.info("unload")
        replyHandler(nil)
    }
}

final class Node: FSItem {
    let fileID: UInt64
    let name: String
    let isDirectory: Bool
    var data: Data
    var children: [Node] = []
    weak var parent: Node?

    init(fileID: UInt64, name: String, isDirectory: Bool, data: Data = Data()) {
        self.fileID = fileID
        self.name = name
        self.isDirectory = isDirectory
        self.data = data
        super.init()
    }
}

final class MemoryVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations {
    let root: Node

    init() {
        root = Node(fileID: 2, name: "", isDirectory: true)
        let hello = Node(fileID: 3, name: "hello.txt", isDirectory: false,
                         data: Data("FSKit에서 보이는 MTP 시험 파일\n".utf8))
        hello.parent = root
        root.children = [hello]
        super.init(volumeID: FSVolume.Identifier(uuid: UUID(uuidString: "6E7A5C1E-0000-4000-8000-000000000002")!),
                   volumeName: FSFileName(string: "MTP 시험"))
    }

    private var errROFS: NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)) }
    private var errNOENT: NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }

    // MARK: Capabilities / statfs / pathconf

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let c = FSVolume.SupportedCapabilities()
        c.supportsPersistentObjectIDs = true
        c.supports64BitObjectIDs = true
        c.supportsHiddenFiles = true
        c.caseFormat = .insensitiveCasePreserving
        return c
    }

    var volumeStatistics: FSStatFSResult {
        let r = FSStatFSResult(fileSystemTypeName: "mtpfs")
        r.blockSize = 4096
        r.ioSize = 65536
        r.totalBytes = 64 << 30
        r.availableBytes = 32 << 30
        r.freeBytes = 32 << 30
        r.usedBytes = 32 << 30
        r.totalBlocks = r.totalBytes / 4096
        r.availableBlocks = r.availableBytes / 4096
        r.freeBlocks = r.freeBytes / 4096
        r.usedBlocks = r.usedBytes / 4096
        return r
    }

    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }

    // MARK: Lifecycle

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }
    func unmount(replyHandler: @escaping () -> Void) { replyHandler() }
    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }

    func activate(options: FSTaskOptions, replyHandler: @escaping (FSItem?, (any Error)?) -> Void) {
        log.info("activate")
        replyHandler(root, nil)
    }

    func deactivate(options: FSDeactivateOptions = [], replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }

    // MARK: Items

    private func attributes(of n: Node) -> FSItem.Attributes {
        let a = FSItem.Attributes()
        a.type = n.isDirectory ? .directory : .file
        a.mode = n.isDirectory ? UInt32(S_IFDIR | 0o755) : UInt32(S_IFREG | 0o644)
        a.linkCount = n.isDirectory ? 2 : 1
        a.uid = getuid()
        a.gid = getgid()
        a.size = UInt64(n.data.count)
        a.allocSize = UInt64(n.data.count)
        a.fileID = FSItem.Identifier(rawValue: n.fileID) ?? .invalid
        a.parentID = FSItem.Identifier(rawValue: n.parent?.fileID ?? 1) ?? .invalid
        var now = timespec(); clock_gettime(CLOCK_REALTIME, &now)
        a.modifyTime = now; a.changeTime = now; a.accessTime = now; a.birthTime = now
        return a
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let n = item as? Node else { return replyHandler(nil, errNOENT) }
        replyHandler(attributes(of: n), nil)
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        replyHandler(nil, errROFS)
    }

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let dir = directory as? Node, let s = name.string,
              let child = dir.children.first(where: { $0.name.caseInsensitiveCompare(s) == .orderedSame })
        else { return replyHandler(nil, nil, errNOENT) }
        replyHandler(child, FSFileName(string: child.name), nil)
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) { replyHandler(nil) }

    func readSymbolicLink(_ item: FSItem, replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem,
                    attributes newAttributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, nil, errROFS)
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, nil, errROFS)
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, errROFS)
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(errROFS)
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName,
                    to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, errROFS)
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier,
                            attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        guard let dir = directory as? Node else { return replyHandler(verifier, errNOENT) }
        var index = Int(cookie.rawValue)
        while index < dir.children.count {
            let c = dir.children[index]
            index += 1
            let ok = packer.packEntry(name: FSFileName(string: c.name),
                                      itemType: c.isDirectory ? .directory : .file,
                                      itemID: FSItem.Identifier(rawValue: c.fileID) ?? .invalid,
                                      nextCookie: FSDirectoryCookie(rawValue: UInt64(index)),
                                      attributes: attributes != nil ? self.attributes(of: c) : nil)
            if !ok { break }
        }
        replyHandler(FSDirectoryVerifier(rawValue: 1), nil)
    }

    // MARK: Data

    func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, (any Error)?) -> Void) {
        guard let n = item as? Node else { return replyHandler(0, errNOENT) }
        let start = Int(offset)
        guard start < n.data.count else { return replyHandler(0, nil) }
        let count = min(length, n.data.count - start, buffer.length)
        buffer.withUnsafeMutableBytes { dst in
            n.data.withUnsafeBytes { src in
                dst.baseAddress!.copyMemory(from: src.baseAddress!.advanced(by: start), byteCount: count)
            }
        }
        replyHandler(count, nil)
    }

    func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler: @escaping (Int, (any Error)?) -> Void) {
        replyHandler(0, errROFS)
    }
}
