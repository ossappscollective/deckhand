import DriveKit
import Foundation

// The write-back stage: data a client writes goes to a staging file on the Mac, and the file is uploaded in one piece when
// a client commits, when writes have been quiet for `idleFlushDelay`, and when the server stops.
extension NFSExport {
    /// A folder of its own inside the staging directory, made on first use.
    func stagingDirectory() throws -> URL {
        if let stagingFolder { return stagingFolder }
        let base = options.stagingDirectory ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("deckhand-nfs-\(String(instance, radix: 16))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stagingFolder = folder
        return folder
    }

    /// How many staging files have a descriptor open now.
    var openStagingFiles: Int { pool.openCount }

    func publishPending() {
        let count = dirtyCount
        pendingWrites.withLock { $0 = count }
    }

    /// `staged` is about to change `generation`: keeps the count of files with pending data.
    func markDirty(_ file: StagedFile, at date: Date = Date()) {
        if !file.isDirty {
            dirtyCount += 1
            publishPending()
        }
        file.markDirty(at: date)
    }

    func discardStaging(_ id: UInt64) {
        guard let file = staged.removeValue(forKey: id) else { return }
        if file.isDirty {
            dirtyCount -= 1
            publishPending()
        }
        file.discard()
        table.nodes[id]?.isHeld = false
    }

    /// The staging file of an existing device file, made on the first change (nothing is downloaded: see `StagedFile`).
    func stage(_ node: Node) async throws -> StagedFile {
        if let file = staged[node.id] { return file }
        guard node.kind == .file else { throw node.kind == .directory ? NFSStat.isdir : NFSStat.inval }
        let attributes = try await effective(node)
        if let file = staged[node.id] { return file }
        let url = try stagingDirectory().appendingPathComponent(String(node.id))
        let file = StagedFile(
            url: url, pool: pool, size: attributes.size, baseSize: attributes.size, permissions: attributes.permissions & 0o777,
            modified: attributes.modified, isNew: false)
        staged[node.id] = file
        node.isHeld = true
        return file
    }

    /// A file made here: empty, and uploaded once something has settled.
    func makeLocalFile(_ node: Node, permissions: UInt16) throws -> StagedFile {
        let url = try stagingDirectory().appendingPathComponent(String(node.id))
        let file = StagedFile(url: url, pool: pool, size: 0, baseSize: 0, permissions: permissions & 0o777, modified: Date(), isNew: true)
        try file.truncate(to: 0)
        staged[node.id] = file
        node.isHeld = true
        node.isLocalNew = true
        markDirty(file)
        scheduleIdleFlush(node.id)
        return file
    }

    func scheduleIdleFlush(_ id: UInt64) {
        guard let file = staged[id], file.idleTask == nil, options.idleFlushDelay >= .zero else { return }
        file.idleTask = Task { [weak file] in
            while !Task.isCancelled {
                guard let file, self.staged[id] === file else { return }
                let due = file.lastWrite + self.options.idleFlushDelay
                if due > .now {
                    try? await Task.sleep(until: due, tolerance: .milliseconds(20), clock: .continuous)
                    continue
                }
                guard file.isDirty else {
                    file.idleTask = nil
                    return
                }
                let generation = file.generation
                do {
                    try await self.flush(id)
                    // A write that came in during the upload found this task still set and did not start another: look again
                    // (the loop waits for the quiet time of that write) instead of leaving it for a COMMIT.
                    if file.isDirty, file.generation > generation, self.staged[id] === file { continue }
                    file.idleTask = nil
                    return
                } catch {
                    file.automaticAttempts += 1
                    self.log?("upload of \(self.table.nodes[id].map { self.path(of: $0) } ?? "#\(id)") failed (try \(file.automaticAttempts)): \(error.localizedDescription)")
                    guard file.automaticAttempts < self.options.maxAutomaticUploadAttempts else {
                        file.idleTask = nil
                        return
                    }
                    try? await Task.sleep(for: self.options.idleFlushDelay * file.automaticAttempts)
                }
            }
        }
    }

    /// Uploads `id` if it has changes that are not on the device. Returns when everything written before the call is there; throws
    /// the error of the upload if it cannot be. With a `patience`, a call that would wait longer throws `NFSStat.jukebox` (the client
    /// asks again) while the upload goes on: a client gives up on a call after about ten seconds, and a big file takes longer than that.
    func flush(_ id: UInt64, patience: Duration? = nil) async throws {
        guard let first = staged[id], table.nodes[id]?.isSilly != true else { return }
        let target = first.generation
        let deadline = patience.map { ContinuousClock.now + $0 }
        while let file = staged[id], file.uploadedGeneration < target {
            if file.flushTask == nil {
                file.flushTask = Task { try await self.upload(id) }
            }
            guard let task = file.flushTask else { continue }
            guard let deadline else {
                try await task.value
                continue
            }
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { throw NFSStat.jukebox }
            let waiter = FlushWaiter()
            file.waiters.append(waiter)
            Task {
                try? await Task.sleep(for: remaining)
                waiter.finish(false)
            }
            if await !waiter.wait() { throw NFSStat.jukebox }
            if file.uploadedGeneration < target, let error = file.lastError, file.flushTask == nil { throw error }
        }
    }

    private func upload(_ id: UInt64) async throws {
        guard let file = staged[id], let node = table.nodes[id] else {
            discardStaging(id)
            return
        }
        defer {
            file.flushTask = nil
            let waiting = file.waiters
            file.waiters = []
            for waiter in waiting { waiter.finish(true) }
        }
        do {
            try await fillHoles(file, node)
            let generation = file.generation
            let size = file.size
            let modified = Date(timeIntervalSince1970: file.modified.timeIntervalSince1970.rounded(.down))
            let permissions = file.permissions
            let clone = try stagingDirectory().appendingPathComponent("\(id).upload")
            try file.snapshot(to: clone)
            defer { try? FileManager.default.removeItem(at: clone) }
            try await fs.upload(from: clone, to: path(of: node), permissions: permissions, modified: modified)
            if file.uploadedGeneration < generation {
                if file.isDirty && generation >= file.generation {
                    dirtyCount -= 1
                    publishPending()
                }
                file.uploadedGeneration = generation
            }
            file.lastError = nil
            file.automaticAttempts = 0
            file.isNew = false
            if table.nodes[id] === node {
                node.isLocalNew = false
                node.uploadedAt = .now
                store(RemoteFileAttributes(kind: .file, size: size, modified: modified, permissions: permissions), in: node)
                readCache.purge(id)
            }
            if !file.isDirty, staged[id] === file { discardStaging(id) }
        } catch {
            file.lastError = Self.deviceError(error)
            throw error
        }
    }

    /// Whether a write puts bytes where the same bytes already are. A client that was told to try its COMMIT again (the upload of a big
    /// file takes longer than `commitPatience`) sends its last buffers again, and taking them for changes uploaded the whole file
    /// again, after downloading it to fill the staging file: a copy of 130 MB went on for ten minutes. A staged file is compared
    /// with what was written; a file this server uploaded a moment ago, with the device (one read of the size of the write).
    func writesNothing(_ node: Node, offset: UInt64, data: [UInt8]) async -> Bool {
        guard !data.isEmpty, offset <= Self.maxFileSize else { return false }
        let range = offset..<(offset + UInt64(data.count))
        do {
            if let file = staged[node.id] {
                guard range.upperBound <= file.size, file.present.gaps(in: range).isEmpty else { return false }
                return try file.readLocal(range).elementsEqual(data)
            }
            guard let uploaded = node.uploadedAt, .now - uploaded < options.retransmitWindow else { return false }
            let attributes = try await effective(node)
            guard range.upperBound <= attributes.size else { return false }
            return try await deviceRead(node, version: attributes, offset: offset, length: data.count).elementsEqual(data)
        } catch {
            return false
        }
    }

    /// Reads from the device the parts of the file nobody wrote, so the file can be uploaded whole.
    private func fillHoles(_ file: StagedFile, _ node: Node) async throws {
        let chunk: UInt64 = 4 << 20
        while true {
            guard let range = file.deviceRanges(in: 0..<file.size).first else { return }
            let length = min(UInt64(range.count), chunk)
            let wanted = range.lowerBound..<(range.lowerBound + length)
            let data = try await fs.read(path(of: node), offset: wanted.lowerBound, length: Int(length))
            // Writes that arrived meanwhile win: only what is still missing is filled.
            for gap in file.present.gaps(in: wanted.lowerBound..<min(wanted.upperBound, file.baseSize)) {
                let from = Int(gap.lowerBound - wanted.lowerBound)
                var piece = Data(count: Int(gap.count))
                if from < data.count {
                    let available = min(data.count - from, Int(gap.count))
                    piece.replaceSubrange(0..<available, with: data.subdata(in: data.startIndex + from..<data.startIndex + from + available))
                }
                try piece.withUnsafeBytes { try file.write($0, at: gap.lowerBound) }
            }
        }
    }

    static func deviceError(_ error: Error) -> DeviceFileSystemError {
        switch error {
        case let error as DeviceFileSystemError: return error
        case let error as POSIXError where error.code == .ENOSPC: return .noSpace
        default: return .failed(error.localizedDescription)
        }
    }

    /// Uploads every file with pending data, and throws the first error (the others are still tried).
    public func flushAll() async throws {
        var first: Error?
        for id in Array(staged.keys) {
            do {
                try await flush(id)
            } catch {
                if first == nil { first = error }
            }
        }
        if let first { throw first }
    }

    /// The end of a server: flushes, and removes what only exists for the clients (the files of an open file that was removed).
    func shutdown() async throws {
        stopped = true
        for file in staged.values { file.idleTask?.cancel(); file.idleTask = nil }
        var failure: Error?
        do { try await flushAll() } catch { failure = error }
        for silly in table.nodes.values where silly.isSilly && !silly.isLocalNew {
            try? await fs.remove(path(of: silly))
        }
        if failure == nil, staged.isEmpty, let folder = stagingFolder {
            try? FileManager.default.removeItem(at: folder)
            stagingFolder = nil
        }
        pool.closeAll()
        snapshots = [:]
        if let failure { throw failure }
    }
}
