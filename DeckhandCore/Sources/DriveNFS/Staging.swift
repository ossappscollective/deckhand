import DriveKit
import Darwin
import Foundation
import Synchronization

/// Sorted, merged byte ranges.
struct IntervalSet: Equatable {
    private(set) var ranges: [Range<UInt64>] = []

    var isEmpty: Bool { ranges.isEmpty }

    mutating func insert(_ range: Range<UInt64>) {
        guard !range.isEmpty else { return }
        var merged = range
        var out: [Range<UInt64>] = []
        out.reserveCapacity(ranges.count + 1)
        var placed = false
        for existing in ranges {
            if existing.upperBound < merged.lowerBound {
                out.append(existing)
            } else if existing.lowerBound > merged.upperBound {
                if !placed {
                    out.append(merged)
                    placed = true
                }
                out.append(existing)
            } else {
                merged = min(existing.lowerBound, merged.lowerBound)..<max(existing.upperBound, merged.upperBound)
            }
        }
        if !placed { out.append(merged) }
        ranges = out
    }

    /// Drops everything at or above `limit`.
    mutating func clip(to limit: UInt64) {
        ranges = ranges.compactMap { range in
            guard range.lowerBound < limit else { return nil }
            return range.lowerBound..<min(range.upperBound, limit)
        }
    }

    /// The parts of `range` that are not in the set, in order.
    func gaps(in range: Range<UInt64>) -> [Range<UInt64>] {
        guard !range.isEmpty else { return [] }
        var out: [Range<UInt64>] = []
        var position = range.lowerBound
        for existing in ranges {
            if existing.upperBound <= position { continue }
            if existing.lowerBound >= range.upperBound { break }
            if existing.lowerBound > position { out.append(position..<existing.lowerBound) }
            position = max(position, existing.upperBound)
            if position >= range.upperBound { break }
        }
        if position < range.upperBound { out.append(position..<range.upperBound) }
        return out
    }
}

/// The write-back copy of one file: a sparse file in a temporary directory on the Mac that holds what clients wrote, plus
/// what is needed to know what the rest of the file is.
///
/// The logical file is `size` bytes long. A byte below `baseSize` that was not written (`present`) is the device's byte
/// at that offset; any other byte that was not written is zero. A file made here has `baseSize` 0, a truncation lowers it,
/// so overwriting a file from the start never downloads it. What is still missing is read from the device when the file is
/// uploaded (the sync protocol cannot write a range).
///
/// Used only by the export actor.
final class StagedFile {
    let url: URL
    private let pool: StagingPool
    private var descriptor: Int32 = -1
    fileprivate var lastTouch: UInt64 = 0

    var size: UInt64
    var baseSize: UInt64
    var present = IntervalSet()
    var permissions: UInt16
    var modified: Date
    /// Made here: the device has no such file yet.
    var isNew: Bool

    /// Counts every change; `uploadedGeneration` is the last one the device has.
    var generation: UInt64 = 0
    var uploadedGeneration: UInt64 = 0
    var lastWrite: ContinuousClock.Instant = .now
    var flushTask: Task<Void, Error>?
    var idleTask: Task<Void, Never>?
    /// Calls that wait for the running upload, for a limited time.
    var waiters: [FlushWaiter] = []
    /// The last upload failed with this, until one works.
    var lastError: DeviceFileSystemError?
    var automaticAttempts = 0

    init(url: URL, pool: StagingPool, size: UInt64, baseSize: UInt64, permissions: UInt16, modified: Date, isNew: Bool) {
        self.url = url
        self.pool = pool
        self.size = size
        self.baseSize = baseSize
        self.permissions = permissions
        self.modified = modified
        self.isNew = isNew
    }

    var isDirty: Bool { generation > uploadedGeneration }

    func markDirty(at date: Date = Date()) {
        generation &+= 1
        modified = date
        lastWrite = .now
    }

    private func open() throws -> Int32 {
        if descriptor >= 0 {
            lastTouch = pool.nextTick()
            return descriptor
        }
        pool.makeRoom(for: self)
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = fd
        lastTouch = pool.nextTick()
        pool.opened(self)
        return fd
    }

    fileprivate func closeDescriptor() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    /// Closes the file and deletes it from disk.
    func discard() {
        idleTask?.cancel()
        closeDescriptor()
        pool.forget(self)
        try? FileManager.default.removeItem(at: url)
    }

    func write(_ data: UnsafeRawBufferPointer, at offset: UInt64) throws {
        let fd = try open()
        var done = 0
        while done < data.count {
            let n = pwrite(fd, data.baseAddress! + done, data.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            done += n
        }
        let end = offset + UInt64(data.count)
        present.insert(offset..<end)
        size = max(size, end)
    }

    /// Reads bytes the file holds on disk (the caller asks only for ranges inside `present` or past `baseSize`).
    func readLocal(_ range: Range<UInt64>) throws -> Data {
        let fd = try open()
        var out = Data(count: Int(range.count))
        var done = 0
        let wanted = out.count
        try out.withUnsafeMutableBytes { buffer in
            while done < wanted {
                let n = pread(fd, buffer.baseAddress! + done, wanted - done, off_t(range.lowerBound) + off_t(done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }  // a hole at the end of the sparse file reads as zeros (Data(count:) is zeroed)
                done += n
            }
        }
        return out
    }

    func truncate(to newSize: UInt64) throws {
        let fd = try open()
        guard ftruncate(fd, off_t(newSize)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if newSize < size {
            present.clip(to: newSize)
            baseSize = min(baseSize, newSize)
        }
        size = newSize
    }

    /// The parts of `range` that come from the device (below `baseSize`, never written).
    func deviceRanges(in range: Range<UInt64>) -> [Range<UInt64>] {
        let limit = min(range.upperBound, baseSize)
        guard range.lowerBound < limit else { return [] }
        return present.gaps(in: range.lowerBound..<limit)
    }

    /// A copy of the file that nothing changes, to upload from while writes go on (a clone on APFS).
    func snapshot(to destination: URL) throws {
        let fd = try open()
        guard ftruncate(fd, off_t(size)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: url, to: destination)
    }
}

/// A call that waits for an upload to end, but not for longer than its patience: resumed once, by whichever comes first.
final class FlushWaiter: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Bool, Never>?
        var result: Bool?
    }

    private let state = Mutex(State())

    /// `true` when the upload ended, `false` when the patience did.
    func finish(_ completed: Bool) {
        let waiting: CheckedContinuation<Bool, Never>? = state.withLock { state in
            guard state.result == nil else { return nil }
            state.result = completed
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(returning: completed)
    }

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let ready: Bool? = state.withLock { state in
                if let result = state.result { return result }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Keeps the number of open staging files low: a Finder copy of thousands of small files has thousands staged at once, and
/// one that is not used is closed and reopened when needed.
final class StagingPool {
    private var open: [ObjectIdentifier: StagedFile] = [:]
    private var tick: UInt64 = 0
    let maxOpen: Int

    init(maxOpen: Int = 48) {
        self.maxOpen = maxOpen
    }

    var openCount: Int { open.count }

    func nextTick() -> UInt64 {
        tick &+= 1
        return tick
    }

    fileprivate func opened(_ file: StagedFile) {
        open[ObjectIdentifier(file)] = file
    }

    fileprivate func forget(_ file: StagedFile) {
        open[ObjectIdentifier(file)] = nil
    }

    /// Closes every open staging file (the files stay on disk). A file and its pool hold each other, so without this the descriptors
    /// of files that were never discarded (an upload that kept failing) would stay open after the server is gone.
    func closeAll() {
        for file in open.values { file.closeDescriptor() }
        open = [:]
    }

    fileprivate func makeRoom(for file: StagedFile) {
        guard open.count >= maxOpen else { return }
        let victims = open.values.filter { $0 !== file }.sorted { $0.lastTouch < $1.lastTouch }
        for victim in victims.prefix(open.count - maxOpen + 1 + maxOpen / 4) {
            victim.closeDescriptor()
            open[ObjectIdentifier(victim)] = nil
        }
    }
}
