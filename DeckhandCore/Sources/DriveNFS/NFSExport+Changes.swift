import DriveKit
import Foundation

// The procedures that change something: WRITE and COMMIT, SETATTR, and the ones that change a folder.
extension NFSExport {
    func withNamespaceLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await namespaceLock.acquire()
        defer { namespaceLock.release() }
        return try await body()
    }

    private func requireDirectory(_ handle: [UInt8]) throws -> Node {
        let node = try resolve(handle)
        guard node.kind == .directory else { throw NFSStat.notdir }
        return node
    }

    static let maxFileSize: UInt64 = 1 << 62

    // MARK: Data

    func write(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let offset = try r.uint64()
        let count = try r.uint32()
        let stable = try r.uint32()
        let data = try r.opaque(maxLength: options.maxTransferSize)
        var out = XDRWriter()
        var node: Node?
        var pre: WccAttr?
        do {
            let target = try resolve(handle)
            node = target
            pre = preAttributes(target)
            try requireWritable()
            guard stable <= 2, Int(count) == data.count else { throw NFSStat.inval }
            switch target.kind {
            case .directory: throw NFSStat.isdir
            case .file: break
            case .symlink, .other: throw NFSStat.inval
            }
            guard offset <= Self.maxFileSize else { throw NFSStat.fbig }
            if target.isOverlay {
                try writeOverlay(target, offset: offset, data: data)
            } else if await writesNothing(target, offset: offset, data: data) {
                if stable != 0, staged[target.id] != nil { try await flush(target.id, patience: options.commitPatience) }
            } else {
                let file = try await stage(target)
                try data.withUnsafeBytes { try file.write($0, at: offset) }
                markDirty(file)
                scheduleIdleFlush(target.id)
                // A client that asks for stable storage gets it: the file is on the device before the reply.
                if stable != 0 { try await flush(target.id, patience: options.commitPatience) }
            }
            out.uint32(0)
            out.wccData(pre: pre, post: await postAttributes(target))
            out.uint32(count)
            out.uint32(stable == 0 ? 0 : 2)
            out.uint64(writeVerifier)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(node))
        }
        return out
    }

    func commit(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        _ = try r.uint64()
        _ = try r.uint32()
        var out = XDRWriter()
        var node: Node?
        var pre: WccAttr?
        do {
            let target = try resolve(handle)
            node = target
            pre = preAttributes(target)
            try requireWritable()
            if staged[target.id] != nil { try await flush(target.id, patience: options.commitPatience) }
            out.uint32(0)
            out.wccData(pre: pre, post: await postAttributes(target))
            out.uint64(writeVerifier)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(node))
        }
        return out
    }

    private func writeOverlay(_ node: Node, offset: UInt64, data: [UInt8]) throws {
        let end = offset + UInt64(data.count)
        let old = node.overlayData.count
        guard end <= UInt64(options.overlayQuota) else { throw NFSStat.nospc }
        let newSize = max(old, Int(end))
        guard overlayBytes + (newSize - old) <= options.overlayQuota else { throw NFSStat.nospc }
        if Int(offset) > old { node.overlayData.append(Data(count: Int(offset) - old)) }
        if !data.isEmpty {
            let range = Int(offset)..<Int(end)
            if range.upperBound > node.overlayData.count {
                node.overlayData.replaceSubrange(range.lowerBound..<node.overlayData.count, with: data)
            } else {
                node.overlayData.replaceSubrange(range, with: data)
            }
        }
        overlayBytes += node.overlayData.count - old
        setOverlayAttributes(node) { $0.modified = Date() }
    }

    private func setOverlayAttributes(_ node: Node, _ change: (inout RemoteFileAttributes) -> Void) {
        var attributes = node.attributes ?? RemoteFileAttributes(kind: node.kind, size: 0, modified: Date(), permissions: 0o644)
        change(&attributes)
        if node.kind == .file { attributes.size = UInt64(node.overlayData.count) }
        node.attributes = attributes
    }

    // MARK: SETATTR

    func setattr(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let attributes = try SetAttributes.decode(&r)
        let guardTime: NFSTime? = try r.bool() ? try r.nfsTime() : nil
        var out = XDRWriter()
        var node: Node?
        var pre: WccAttr?
        do {
            let target = try resolve(handle)
            node = target
            pre = preAttributes(target)
            try requireWritable()
            if let guardTime, try await nfsAttributes(target).ctime != guardTime { throw NFSStat.notSync }
            try await apply(attributes, to: target)
            out.uint32(0)
            out.wccData(pre: pre, post: await postAttributes(target))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(node))
        }
        return out
    }

    /// Size, mode and modification time (the owner and the access time are accepted and ignored). A file with pending writes changes
    /// in its staging file; anything else goes to the device.
    func apply(_ set: SetAttributes, to node: Node) async throws {
        if let size = set.size {
            switch node.kind {
            case .directory: throw NFSStat.isdir
            case .file: try await resize(node, to: size)
            case .symlink, .other: throw NFSStat.inval
            }
        }
        let permissions = set.mode.map { UInt16($0 & 0o777) }
        let modified: Date?
        switch set.mtime {
        case .unchanged: modified = nil
        case .server: modified = Date()
        case .client(let time): modified = time.date
        }
        guard permissions != nil || modified != nil else { return }
        if node.isOverlay {
            setOverlayAttributes(node) {
                if let permissions { $0.permissions = permissions }
                if let modified { $0.modified = modified }
            }
            return
        }
        guard node.kind == .file || node.kind == .directory else { return }
        if let file = staged[node.id] {
            if let permissions { file.permissions = permissions }
            markDirty(file, at: modified ?? file.modified)
            scheduleIdleFlush(node.id)
            return
        }
        let path = path(of: node)
        if let permissions { try await fs.setPermissions(path, to: permissions) }
        if let modified { try await fs.setModified(path, to: modified) }
        if var cached = node.attributes {
            if let permissions { cached.permissions = permissions }
            if let modified { cached.modified = modified }
            store(cached, in: node)
        }
    }

    private func resize(_ node: Node, to size: UInt64) async throws {
        guard size <= Self.maxFileSize else { throw NFSStat.fbig }
        if node.isOverlay {
            guard size <= UInt64(options.overlayQuota) else { throw NFSStat.nospc }
            let old = node.overlayData.count
            guard overlayBytes + (Int(size) - old) <= options.overlayQuota else { throw NFSStat.nospc }
            if Int(size) < old {
                node.overlayData = node.overlayData.prefix(Int(size))
            } else {
                node.overlayData.append(Data(count: Int(size) - old))
            }
            overlayBytes += node.overlayData.count - old
            setOverlayAttributes(node) { $0.modified = Date() }
            return
        }
        if staged[node.id] == nil, try await effective(node).size == size { return }
        let file = try await stage(node)
        guard file.size != size else { return }
        try file.truncate(to: size)
        markDirty(file)
        scheduleIdleFlush(node.id)
    }

    // MARK: Making things

    func create(_ r: inout XDRReader) async throws -> XDRWriter {
        let dirHandle = try r.fileHandle()
        let name = try r.filename()
        let how = try r.uint32()
        var set = SetAttributes()
        var verifier: UInt64?
        switch how {
        case 0, 1: set = try SetAttributes.decode(&r)
        case 2: verifier = try r.uint64()
        default: throw XDRError.invalid
        }
        var out = XDRWriter()
        var dir: Node?
        var pre: WccAttr?
        do {
            let directory = try requireDirectory(dirHandle)
            dir = directory
            pre = preAttributes(directory)
            try requireWritable()
            try validateNew(name: name)
            let result: Node = try await withNamespaceLock {
                if let existing = try await child(of: directory, named: name, fresh: true) {
                    switch how {
                    case 2:
                        guard existing.createVerifier == verifier else { throw NFSStat.exist }
                    case 1:
                        throw NFSStat.exist
                    default:
                        guard existing.kind != .directory else { throw NFSStat.isdir }
                        try await apply(set, to: existing)
                    }
                    return existing
                }
                return try await makeFile(in: directory, name: name, set: set, verifier: verifier)
            }
            out.uint32(0)
            out.postOpHandle(handle(for: result))
            out.postOpAttr(await postAttributes(result))
            out.wccData(pre: pre, post: await postAttributes(dir))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(dir))
        }
        return out
    }

    private func makeFile(in directory: Node, name: String, set: SetAttributes, verifier: UInt64?) async throws -> Node {
        let permissions = set.mode.map { UInt16($0 & 0o777) } ?? 0o644
        let node: Node
        if directory.isOverlay || MacJunk.isJunk(name) {
            try makeRoomForOverlay(keeping: directory)
            node = table.addChild(of: directory, name: name, kind: .file, isOverlay: true)
            node.attributes = RemoteFileAttributes(kind: .file, size: 0, modified: Date(), permissions: permissions)
        } else {
            node = table.addChild(of: directory, name: name, kind: .file, isOverlay: false)
            do {
                _ = try makeLocalFile(node, permissions: permissions)
            } catch {
                drop(node)
                throw error
            }
        }
        node.createVerifier = verifier
        touchDirectory(directory)
        table.evictIfNeeded()
        var rest = set
        rest.mode = nil
        if rest.size == 0 { rest.size = nil }
        do {
            try await apply(rest, to: node)
        } catch {
            drop(node)
            throw error
        }
        return node
    }

    func mkdir(_ r: inout XDRReader) async throws -> XDRWriter {
        let dirHandle = try r.fileHandle()
        let name = try r.filename()
        let set = try SetAttributes.decode(&r)
        var out = XDRWriter()
        var dir: Node?
        var pre: WccAttr?
        do {
            let directory = try requireDirectory(dirHandle)
            dir = directory
            pre = preAttributes(directory)
            try requireWritable()
            try validateNew(name: name)
            let result: Node = try await withNamespaceLock {
                if try await child(of: directory, named: name, fresh: true) != nil { throw NFSStat.exist }
                let permissions = set.mode.map { UInt16($0 & 0o777) } ?? 0o775
                let attributes = RemoteFileAttributes(kind: .directory, size: 4096, modified: Date(), permissions: permissions)
                let node: Node
                if directory.isOverlay || MacJunk.isJunk(name) {
                    try makeRoomForOverlay(keeping: directory)
                    node = table.addChild(of: directory, name: name, kind: .directory, isOverlay: true)
                    node.attributes = attributes
                } else {
                    try await fs.makeDirectory(path(of: directory, child: name))
                    node = table.addChild(of: directory, name: name, kind: .directory, isOverlay: false)
                    store(attributes, in: node)
                }
                touchDirectory(directory)
                table.evictIfNeeded()
                return node
            }
            out.uint32(0)
            out.postOpHandle(handle(for: result))
            out.postOpAttr(await postAttributes(result))
            out.wccData(pre: pre, post: await postAttributes(dir))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(dir))
        }
        return out
    }

    /// Android storage has no links of any kind or special files (and `/sdcard` is FAT-like), so these answer NOTSUPP.
    func symlink(_ r: inout XDRReader) async throws -> XDRWriter {
        let dirHandle = try r.fileHandle()
        _ = try r.filename()
        _ = try SetAttributes.decode(&r)
        _ = try r.opaque(maxLength: NFSLimits.maxPath)
        return await notSupportedInDirectory(dirHandle)
    }

    func mknod(_ r: inout XDRReader) async throws -> XDRWriter {
        let dirHandle = try r.fileHandle()
        _ = try r.filename()
        switch try r.uint32() {
        case 3, 4:  // block, character device
            _ = try SetAttributes.decode(&r)
            _ = try r.uint32()
            _ = try r.uint32()
        case 6, 7:  // socket, fifo
            _ = try SetAttributes.decode(&r)
        case 1, 2, 5:  // regular, directory, link: not a MKNOD type
            break
        default:
            throw XDRError.invalid
        }
        return await notSupportedInDirectory(dirHandle)
    }

    private func notSupportedInDirectory(_ dirHandle: [UInt8]) async -> XDRWriter {
        var out = XDRWriter()
        let dir = try? resolve(dirHandle)
        out.uint32(NFSStat.notSupp.rawValue)
        out.wccData(pre: dir.flatMap { preAttributes($0) }, post: await postAttributes(dir))
        return out
    }

    func link(_ r: inout XDRReader) async throws -> XDRWriter {
        let fileHandle = try r.fileHandle()
        let dirHandle = try r.fileHandle()
        _ = try r.filename()
        var out = XDRWriter()
        let file = try? resolve(fileHandle)
        let dir = try? resolve(dirHandle)
        out.uint32(NFSStat.notSupp.rawValue)
        out.postOpAttr(await postAttributes(file))
        out.wccData(pre: dir.flatMap { preAttributes($0) }, post: await postAttributes(dir))
        return out
    }

    // MARK: Removing and renaming

    func remove(_ r: inout XDRReader, directory isDirectory: Bool) async throws -> XDRWriter {
        let dirHandle = try r.fileHandle()
        let name = try r.filename()
        var out = XDRWriter()
        var dir: Node?
        var pre: WccAttr?
        do {
            let directory = try requireDirectory(dirHandle)
            dir = directory
            pre = preAttributes(directory)
            try requireWritable()
            try validate(name: name)
            if name == "." || name == ".." { throw NFSStat.inval }
            try await withNamespaceLock {
                try await removeEntry(in: directory, named: name, directory: isDirectory)
            }
            out.uint32(0)
            out.wccData(pre: pre, post: await postAttributes(dir))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: pre, post: await postAttributes(dir))
        }
        return out
    }

    private func removeEntry(in directory: Node, named name: String, directory wantsDirectory: Bool) async throws {
        guard let node = try await child(of: directory, named: name) else { throw NFSStat.noent }
        if wantsDirectory {
            guard node.kind == .directory else { throw NFSStat.notdir }
        } else {
            guard node.kind != .directory else { throw NFSStat.isdir }
        }
        if node.isPinned { throw NFSStat.acces }
        if node.isOverlay || node.isLocalNew {
            if wantsDirectory, !node.children.isEmpty { throw NFSStat.notEmpty }
            drop(node)
            touchDirectory(directory)
            return
        }
        if wantsDirectory {
            let blockers = node.children.values.contains { id in
                guard let child = table.nodes[id] else { return false }
                return child.isOverlay || child.isLocalNew
            }
            if blockers { throw NFSStat.notEmpty }
        }
        let path = path(of: node)
        // A file is gone for good: what it still waits to upload must not come back.
        if let running = staged[node.id]?.flushTask { _ = try? await running.value }
        discardStaging(node.id)
        do {
            try await fs.remove(path)
        } catch DeviceFileSystemError.notFound {
            // already gone
        } catch DeviceFileSystemError.notEmpty where wantsDirectory {
            // A folder that looks empty may still hold the files macOS wrote there before: they are not shown, and not the client's to keep.
            try await removeHiddenJunk(in: path)
            try await fs.remove(path)
        }
        drop(node)
        touchDirectory(directory)
    }

    private func removeHiddenJunk(in path: String) async throws {
        let entries = try await fs.list(path)
        guard entries.allSatisfy({ MacJunk.isJunk($0.name) }) else { throw NFSStat.notEmpty }
        for entry in entries {
            try await fs.remove(path == "/" ? "/\(entry.name)" : "\(path)/\(entry.name)")
        }
    }

    func rename(_ r: inout XDRReader) async throws -> XDRWriter {
        let fromHandle = try r.fileHandle()
        let fromName = try r.filename()
        let toHandle = try r.fileHandle()
        let toName = try r.filename()
        var out = XDRWriter()
        var fromDir: Node?
        var toDir: Node?
        var fromPre: WccAttr?
        var toPre: WccAttr?
        do {
            let from = try requireDirectory(fromHandle)
            fromDir = from
            fromPre = preAttributes(from)
            let to = try requireDirectory(toHandle)
            toDir = to
            toPre = preAttributes(to)
            try requireWritable()
            try validate(name: fromName)
            if fromName == "." || fromName == ".." { throw NFSStat.inval }
            try validateNew(name: toName)
            // What the source holds is uploaded before the namespace lock is taken, so a big file does not stop every other change of
            // the export while it goes (the client is told to ask again if it takes longer than it waits).
            if let source = try await child(of: from, named: fromName), !source.isLocalNew, !MacJunk.isSillyRename(toName) {
                try await flushUnder(source, patience: options.commitPatience)
            }
            try await withNamespaceLock {
                try await move(from, fromName, to, toName)
            }
            out.uint32(0)
            out.wccData(pre: fromPre, post: await postAttributes(fromDir))
            out.wccData(pre: toPre, post: await postAttributes(toDir))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.wccData(pre: fromPre, post: await postAttributes(fromDir))
            out.wccData(pre: toPre, post: await postAttributes(toDir))
        }
        return out
    }

    private func move(_ fromDir: Node, _ fromName: String, _ toDir: Node, _ toName: String) async throws {
        guard let source = try await child(of: fromDir, named: fromName) else { throw NFSStat.noent }
        let existing = try await child(of: toDir, named: toName, fresh: true)
        if existing === source { return }
        if source.isPinned { throw NFSStat.acces }
        if source.kind == .directory, table.isInside(toDir, of: source) { throw NFSStat.inval }
        let targetIsOverlay = toDir.isOverlay || MacJunk.isJunk(toName)
        var silly = false
        if source.isOverlay {
            guard targetIsOverlay else { throw NFSStat.xdev }
        } else if targetIsOverlay {
            // A client that removes a file it still has open renames it to .nfs.xxx first and removes that when it closes.
            // (In the folder the file is in: that is where the kernel does it.)
            guard MacJunk.isSillyRename(toName), !toDir.isOverlay, toDir === fromDir, source.kind != .directory else { throw NFSStat.xdev }
            silly = true
        }
        if let existing {
            if existing.isPinned { throw NFSStat.acces }
            if source.kind == .directory {
                guard existing.kind == .directory else { throw NFSStat.notdir }
                if !existing.children.isEmpty, existing.children.values.contains(where: { table.nodes[$0].map { $0.isOverlay || $0.isLocalNew } ?? false }) {
                    throw NFSStat.notEmpty
                }
            } else {
                guard existing.kind != .directory else { throw NFSStat.isdir }
            }
        }
        if source.isOverlay {
            if let existing { drop(existing) }
            table.move(source, to: toDir, name: toName)
        } else {
            // A file made here and not uploaded yet has nothing on the device to move: its upload goes to the new name.
            // Normally nothing is left to upload (see `rename`); what a client wrote since is waited for only as long as a client waits.
            if !silly, !source.isLocalNew { try await flushUnder(source, patience: options.commitPatience) }
            let from = path(of: source)
            let to = path(of: toDir, child: toName)
            if let existing {
                if let running = staged[existing.id]?.flushTask { _ = try? await running.value }
                if existing.kind == .directory, !existing.isLocalNew {
                    try await fs.remove(path(of: existing))  // a folder is replaced only when it is empty (the device refuses otherwise)
                }
                discardStaging(existing.id)
                drop(existing)
            }
            if !source.isLocalNew {
                do {
                    try await fs.move(from, to: to)
                } catch DeviceFileSystemError.alreadyExists {
                    try await fs.remove(to)
                    try await fs.move(from, to: to)
                }
            }
            guard table.nodes[source.id] === source else { throw NFSStat.stale }
            table.move(source, to: toDir, name: toName)
            source.isSilly = silly
            readCache.purge(source.id)
        }
        touchDirectory(fromDir)
        touchDirectory(toDir)
    }

    /// Uploads what is waiting for `node` (or for anything below it), so a move on the device moves the data too.
    /// With a `patience`, a flush that is not done in time throws `NFSStat.jukebox` (the upload goes on, and the client asks again).
    private func flushUnder(_ node: Node, patience: Duration? = nil) async throws {
        let deadline = patience.map { ContinuousClock.now + $0 }
        func remaining() throws -> Duration? {
            guard let deadline else { return nil }
            let left = deadline - ContinuousClock.now
            guard left > .zero else { throw NFSStat.jukebox }
            return left
        }
        if node.kind == .file {
            if staged[node.id] != nil { try await flush(node.id, patience: try remaining()) }
            return
        }
        for id in Array(staged.keys) where table.nodes[id].map({ table.isInside($0, of: node) }) ?? false {
            try await flush(id, patience: try remaining())
        }
    }
}
