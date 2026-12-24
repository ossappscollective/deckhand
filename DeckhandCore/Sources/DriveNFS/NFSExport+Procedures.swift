import DriveKit
import Foundation

/// A scan of a folder, kept while a client pages through it: cookies are positions in `entries`, the cookie verifier is `id`.
final class DirSnapshot {
    struct Entry {
        var name: String
        var attributes: RemoteFileAttributes
    }

    let id: UInt64
    let directory: UInt64
    let entries: [Entry]
    var lastUsed: ContinuousClock.Instant = .now

    init(id: UInt64, directory: UInt64, entries: [Entry]) {
        self.id = id
        self.directory = directory
        self.entries = entries
    }
}

extension NFSExport {
    /// Runs one NFS v3 procedure. Throws only when the arguments cannot be decoded (the server answers GARBAGE_ARGS); every other
    /// failure is the status of the reply.
    func handle(procedure: UInt32, arguments: XDRReader) async throws -> [UInt8] {
        var r = arguments
        let out: XDRWriter
        switch NFSProgram.Procedure(rawValue: procedure) {
        case .null: out = XDRWriter()
        case .getattr: out = try await getattr(&r)
        case .setattr: out = try await setattr(&r)
        case .lookup: out = try await lookup(&r)
        case .access: out = try await access(&r)
        case .readlink: out = try await readlink(&r)
        case .read: out = try await read(&r)
        case .write: out = try await write(&r)
        case .create: out = try await create(&r)
        case .mkdir: out = try await mkdir(&r)
        case .symlink: out = try await symlink(&r)
        case .mknod: out = try await mknod(&r)
        case .remove: out = try await remove(&r, directory: false)
        case .rmdir: out = try await remove(&r, directory: true)
        case .rename: out = try await rename(&r)
        case .link: out = try await link(&r)
        case .readdir: out = try await readdir(&r, plus: false)
        case .readdirplus: out = try await readdir(&r, plus: true)
        case .fsstat: out = try await fsstat(&r)
        case .fsinfo: out = try await fsinfo(&r)
        case .pathconf: out = try await pathconf(&r)
        case .commit: out = try await commit(&r)
        case nil: throw XDRError.invalid
        }
        return out.bytes
    }

    private func requireDirectory(_ handle: [UInt8]) throws -> Node {
        let node = try resolve(handle)
        guard node.kind == .directory else { throw NFSStat.notdir }
        return node
    }

    // MARK: Attributes and lookups

    private func getattr(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        var out = XDRWriter()
        do {
            let node = try resolve(handle)
            // A failed upload is reported where the client looks: the next time it asks about the file.
            if let error = staged[node.id]?.lastError { throw error }
            let attributes = try await nfsAttributes(node)
            out.uint32(0)
            out.fattr(attributes)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
        }
        return out
    }

    private func lookup(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let name = try r.filename()
        var out = XDRWriter()
        var dir: Node?
        do {
            let directory = try requireDirectory(handle)
            dir = directory
            let target: Node
            switch name {
            case ".": target = directory
            case "..": target = table.parent(of: directory)
            default:
                try validate(name: name)
                guard let found = try await child(of: directory, named: name) else { throw NFSStat.noent }
                target = found
            }
            let attributes = try await nfsAttributes(target)
            out.uint32(0)
            out.fileHandle(self.handle(for: target))
            out.postOpAttr(attributes)
            out.postOpAttr(await postAttributes(directory))
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(await postAttributes(dir))
        }
        return out
    }

    private func access(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let wanted = try r.uint32()
        var out = XDRWriter()
        do {
            let node = try resolve(handle)
            let attributes = try await nfsAttributes(node)
            var granted: UInt32 = 0x01  // READ
            switch node.kind {
            case .directory:
                granted |= 0x02  // LOOKUP
                if !options.readOnly { granted |= 0x04 | 0x08 | 0x10 }  // MODIFY, EXTEND, DELETE
            case .file:
                if !options.readOnly { granted |= 0x04 | 0x08 }
                if attributes.mode & 0o111 != 0 { granted |= 0x20 }  // EXECUTE
            case .symlink, .other:
                break
            }
            out.uint32(0)
            out.postOpAttr(attributes)
            out.uint32(granted & wanted)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(nil)
        }
        return out
    }

    private func readlink(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        var out = XDRWriter()
        var node: Node?
        do {
            let target = try self.resolve(handle)
            node = target
            guard target.kind == .symlink else { throw NFSStat.inval }
            let destination = try await fs.readLink(path(of: target))
            guard destination.utf8.count <= NFSLimits.maxPath else { throw NFSStat.nameTooLong }
            out.uint32(0)
            out.postOpAttr(await postAttributes(target))
            out.string(destination)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(await postAttributes(node))
        }
        return out
    }

    // MARK: Reading

    private func read(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let offset = try r.uint64()
        let requested = try r.uint32()
        var out = XDRWriter()
        var node: Node?
        do {
            let target = try self.resolve(handle)
            node = target
            switch target.kind {
            case .directory: throw NFSStat.isdir
            case .file: break
            case .symlink, .other: throw NFSStat.inval
            }
            let count = min(Int(requested), options.maxTransferSize)
            let attributes = try await effective(target)
            var data = Data()
            var eof = true
            if offset > Self.maxFileSize {
                // Nothing lives that far (a WRITE there is FBIG): it is the end of the file, and no arithmetic below sees the offset.
            } else if target.isOverlay {
                let size = UInt64(target.overlayData.count)
                if offset < size {
                    let from = target.overlayData.startIndex + Int(offset)
                    data = target.overlayData.subdata(in: from..<from + min(count, Int(size - offset)))
                }
                eof = offset + UInt64(data.count) >= size
            } else if let file = staged[target.id] {
                data = try await readStaged(file, target, offset: offset, count: count)
                eof = offset + UInt64(data.count) >= (staged[target.id]?.size ?? file.size)
            } else if offset < attributes.size {
                let wanted = Int(min(UInt64(count), attributes.size - offset))
                data = try await deviceRead(target, version: attributes, offset: offset, length: wanted)
                eof = data.count < wanted || offset + UInt64(data.count) >= attributes.size
            }
            if data.count > count { data = data.prefix(count) }  // whatever the device returned, never more than was asked for
            out.uint32(0)
            out.postOpAttr(await postAttributes(target))
            out.uint32(UInt32(data.count))
            out.bool(eof)
            out.opaque(data)
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(await postAttributes(node))
        }
        return out
    }

    /// A read of a file with pending writes: what was written comes from the staging file, the rest from the device.
    func readStaged(_ file: StagedFile, _ node: Node, offset: UInt64, count: Int) async throws -> Data {
        let (wantedEnd, overflowed) = offset.addingReportingOverflow(UInt64(count))
        let end = min(overflowed ? UInt64.max : wantedEnd, file.size)
        guard offset < end else { return Data() }
        let whole = offset..<end
        var fetched: [(range: Range<UInt64>, data: Data)] = []
        for _ in 0..<4 {
            let wanted = file.deviceRanges(in: whole).filter { range in
                !fetched.contains { $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound }
            }
            if wanted.isEmpty { break }
            for range in wanted {
                let data = try await fs.read(path(of: node), offset: range.lowerBound, length: Int(range.count))
                fetched.append((range, data))
            }
        }
        // Nothing is awaited from here: the file cannot change under the assembly.
        guard staged[node.id] === file else { throw NFSStat.stale }
        let end2 = min(end, file.size)
        guard offset < end2 else { return Data() }
        var out = try file.readLocal(offset..<end2)
        for range in file.deviceRanges(in: offset..<end2) {
            guard let source = fetched.first(where: { $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound }) else { continue }
            let from = source.data.startIndex + Int(range.lowerBound - source.range.lowerBound)
            let available = max(0, min(Int(range.count), source.data.endIndex - from))
            if available > 0 {
                out.replaceSubrange(Int(range.lowerBound - offset)..<Int(range.lowerBound - offset) + available, with: source.data.subdata(in: from..<from + available))
            }
        }
        return out
    }

    // MARK: Directories

    private func readdir(_ r: inout XDRReader, plus: Bool) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        let cookie = try r.uint64()
        let verifier = try r.uint64()
        // A client says how much it takes; the server also never answers with more than it hands out for a READ.
        let limit = options.maxTransferSize
        let dirCount: Int
        let maxCount: Int
        if plus {
            dirCount = min(Int(try r.uint32()), limit)
            maxCount = min(Int(try r.uint32()), limit)
        } else {
            maxCount = min(Int(try r.uint32()), limit)
            dirCount = maxCount
        }
        var out = XDRWriter()
        var dir: Node?
        do {
            let directory = try requireDirectory(handle)
            dir = directory
            let snapshot: DirSnapshot
            if cookie == 0 {
                snapshot = try await makeSnapshot(directory)
            } else {
                guard let known = snapshots[verifier], known.directory == directory.id,
                      .now < known.lastUsed + options.snapshotLifetime
                else { throw NFSStat.badCookie }
                snapshot = known
            }
            snapshot.lastUsed = .now
            let total = snapshot.entries.count + 2
            guard cookie <= UInt64(total) else { throw NFSStat.badCookie }
            var body = XDRWriter(capacity: min(maxCount, 64 * 1024))
            var used = 8 + 4 + 4 + 4 + 84 + 8 + 4  // what the fixed parts of the reply take of maxCount
            var listed = 0
            var emitted = 0
            var index = Int(cookie)
            while index < total {
                let name: String
                let node: Node
                var attributes: RemoteFileAttributes?
                switch index {
                case 0:
                    name = "."
                    node = directory
                case 1:
                    name = ".."
                    node = table.parent(of: directory)
                default:
                    let entry = snapshot.entries[index - 2]
                    name = entry.name
                    node = ensureChild(of: directory, entry)
                    attributes = staged[node.id].map {
                        RemoteFileAttributes(kind: .file, size: $0.size, modified: $0.modified, permissions: $0.permissions)
                    } ?? entry.attributes
                }
                let nameSize = 4 + (name.utf8.count + 3) / 4 * 4
                let dirInfo = 4 + 8 + nameSize + 8
                let full = dirInfo + (plus ? 4 + 4 + 84 + 4 + 4 + NFSLimits.handleSize : 0)
                if listed + dirInfo > dirCount || used + full > maxCount {
                    if emitted == 0 { throw NFSStat.tooSmall }
                    break
                }
                body.bool(true)
                body.uint64(node.id)
                body.string(name)
                body.uint64(UInt64(index + 1))
                if plus {
                    var known = attributes ?? node.attributes
                    if index == 0 { known = try? await effective(node) }
                    body.postOpAttr(known.map { nfsAttributes(node, $0) })
                    body.postOpHandle(index == 1 ? nil : self.handle(for: node))
                }
                listed += dirInfo
                used += full
                emitted += 1
                index += 1
            }
            body.bool(false)
            body.bool(index >= total)
            out.uint32(0)
            out.postOpAttr(await postAttributes(directory))
            out.uint64(snapshot.id)
            out.append(body)
            table.evictIfNeeded()
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(await postAttributes(dir))
        }
        return out
    }

    private func ensureChild(of directory: Node, _ entry: DirSnapshot.Entry) -> Node {
        if let id = directory.children[entry.name], let node = table.node(id) { return node }
        let node = table.addChild(of: directory, name: entry.name, kind: entry.attributes.kind, isOverlay: false)
        store(entry.attributes, in: node)
        return node
    }

    /// One `list` of the device, merged with what only exists here (files not uploaded yet, files of macOS), sorted by name. The
    /// attributes of every entry go into the nodes already known, so the stat storm that follows a listing never reaches the device.
    private func makeSnapshot(_ directory: Node) async throws -> DirSnapshot {
        var entries: [String: RemoteFileAttributes] = [:]
        if !directory.isOverlay {
            let listed: [RemoteEntry]
            // The listing is a picture of the device from before the await: what was made or moved here since is not in it.
            let before = table.generation
            do {
                listed = try await fs.list(path(of: directory))
            } catch DeviceFileSystemError.notFound {
                if directory.id != InodeTable.rootID { drop(directory) }
                throw NFSStat.stale
            }
            for entry in listed where !MacJunk.isJunk(entry.name) && entry.name != "." && entry.name != ".." && (try? validate(name: entry.name)) != nil {
                entries[entry.name] = entry.attributes
            }
            for (name, id) in directory.children {
                guard let known = table.nodes[id], !(known.isOverlay || known.isLocalNew || known.isHeld || known.isSilly) else { continue }
                // Not in the listing, but newer than it, or holding data that is not on the device yet: it is not "gone from the device".
                if known.changedAt > before || hasPendingData(below: known) {
                    if let fresh = entries[name], fresh.kind == known.kind, known.changedAt <= before { store(fresh, in: known) }
                    continue
                }
                if let fresh = entries[name], fresh.kind == known.kind {
                    store(fresh, in: known)
                } else {
                    drop(known)
                }
            }
        }
        for (name, id) in directory.children {
            guard let known = table.nodes[id], !known.isSilly else { continue }
            if known.isOverlay || known.isLocalNew || known.isHeld, let attributes = try? await effective(known) {
                entries[name] = attributes
            }
        }
        let sorted = entries.sorted { Array($0.key.utf8).lexicographicallyPrecedes(Array($1.key.utf8)) }
        let snapshot = DirSnapshot(id: ((instance >> 32) << 32) | UInt64(UInt32(truncatingIfNeeded: nextSnapshot)), directory: directory.id, entries: sorted.map { .init(name: $0.key, attributes: $0.value) })
        nextSnapshot &+= 1
        snapshots[snapshot.id] = snapshot
        // The scan that was used least recently goes, not the oldest one: a client paging through a big folder keeps using its
        // scan while others start and end (a Linux client that asks for a page of a scan that is gone gets BAD_COOKIE and starts again).
        while snapshots.count > options.maxSnapshots, let idle = snapshots.values.filter({ $0 !== snapshot }).min(by: { $0.lastUsed < $1.lastUsed }) {
            snapshots[idle.id] = nil
        }
        return snapshot
    }

    /// Whether `node` or something below it holds data (or a name) that only exists here: a file with pending writes, one that was made
    /// here and is not uploaded, an in-memory file. Forgetting such a node would lose what a client was told is written.
    private func hasPendingData(below node: Node) -> Bool {
        var stack = [node]
        var steps = 0
        while steps < 100_000, !stack.isEmpty {
            let current = stack.removeLast()
            steps += 1
            if current.isHeld || current.isLocalNew || current.isSilly { return true }
            if staged[current.id] != nil { return true }
            if current.isOverlay, !current.overlayData.isEmpty { return true }
            for id in current.children.values { if let child = table.nodes[id] { stack.append(child) } }
        }
        return false
    }

    // MARK: File system information

    private func fsstat(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        var out = XDRWriter()
        var node: Node?
        do {
            let target = try self.resolve(handle)
            node = target
            let usage = try await volumeUsage()
            let files: UInt64 = 1 << 24
            out.uint32(0)
            out.postOpAttr(await postAttributes(target))
            out.uint64(usage.totalBytes)
            out.uint64(usage.freeBytes)
            out.uint64(usage.freeBytes)
            out.uint64(files)
            out.uint64(files - UInt64(min(table.count, Int(files))))
            out.uint64(files - UInt64(min(table.count, Int(files))))
            out.uint32(0)  // invarsec
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(await postAttributes(node))
        }
        return out
    }

    private func volumeUsage() async throws -> RemoteVolumeUsage {
        if let cached = volumeUsageCache, .now < cached.expires { return cached.usage }
        do {
            let usage = try await fs.volumeUsage(of: rootPath)
            volumeUsageCache = (usage, .now + .seconds(10))
            return usage
        } catch {
            if let cached = volumeUsageCache { return cached.usage }
            throw error
        }
    }

    private func fsinfo(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        var out = XDRWriter()
        do {
            let node = try resolve(handle)
            let size = UInt32(options.maxTransferSize)
            out.uint32(0)
            out.postOpAttr(await postAttributes(node))
            out.uint32(size)  // rtmax
            out.uint32(size)  // rtpref
            out.uint32(4096)  // rtmult
            out.uint32(size)  // wtmax
            out.uint32(size)  // wtpref
            out.uint32(4096)  // wtmult
            out.uint32(32 * 1024)  // dtpref
            out.uint64(UInt64(Int64.max))  // maxfilesize
            out.nfsTime(NFSTime(seconds: 1, nanoseconds: 0))  // time_delta
            out.uint32(0x08 | 0x10)  // FSF3_HOMOGENEOUS | FSF3_CANSETTIME
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(nil)
        }
        return out
    }

    private func pathconf(_ r: inout XDRReader) async throws -> XDRWriter {
        let handle = try r.fileHandle()
        var out = XDRWriter()
        do {
            let node = try resolve(handle)
            out.uint32(0)
            out.postOpAttr(await postAttributes(node))
            out.uint32(1)  // linkmax
            out.uint32(UInt32(NFSLimits.maxName))
            out.bool(true)  // no_trunc
            out.bool(true)  // chown_restricted
            out.bool(false)  // case_insensitive
            out.bool(true)  // case_preserving
        } catch {
            out = XDRWriter()
            out.uint32(nfsStatus(for: error).rawValue)
            out.postOpAttr(nil)
        }
        return out
    }
}
