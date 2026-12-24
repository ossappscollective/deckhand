import DriveKit
import Foundation

/// The mode bits of `st_mode` that tell what an item is.
enum UnixMode {
    static let typeMask: UInt32 = 0o170000
    static let directory: UInt32 = 0o040000
    static let regular: UInt32 = 0o100000
    static let symlink: UInt32 = 0o120000

    static func kind(_ mode: UInt32) -> RemoteFileAttributes.Kind {
        switch mode & typeMask {
        case regular: .file
        case directory: .directory
        case symlink: .symlink
        default: .other
        }
    }
}

struct SyncStat: Equatable {
    var mode: UInt32
    var size: UInt64
    var modified: Int64
    var isDirectory: Bool { mode & UnixMode.typeMask == UnixMode.directory }

    var attributes: RemoteFileAttributes {
        RemoteFileAttributes(kind: UnixMode.kind(mode), size: size, modified: Date(timeIntervalSince1970: TimeInterval(modified)),
                             permissions: UInt16(mode & 0o7777))
    }
}

struct SyncDirectoryEntry: Equatable {
    var name: String
    var stat: SyncStat
}

/// One connection that speaks the adb `sync:` protocol: what `adb pull`, `push` and `ls` talk. Frames are an id of four
/// letters and a 32-bit little-endian number, as the adb sources document them (`file_sync_protocol.h`).
///
/// A session is used by one operation at a time. `isClean` says the last operation read its whole answer, so the
/// connection can serve the next one; a session that ended an operation in any other way must be closed.
final class SyncSession {
    /// The longest path adbd takes in a sync request.
    static let maxPathBytes = 1024
    /// The most bytes adbd takes in one `DATA` frame.
    static let maxDataBytes = 64 * 1024
    /// The most bytes of names one listing may hold (and, from the options, the most entries): a device that never says `DONE`
    /// must not fill the memory.
    static let maxListingNameBytes = 128 << 20

    let socket: AdbSocket
    let usesV2: Bool
    let maxListingEntries: Int
    private(set) var isClean = true

    init(socket: AdbSocket, usesV2: Bool, maxListingEntries: Int = 1_000_000) {
        self.socket = socket
        self.usesV2 = usesV2
        self.maxListingEntries = maxListingEntries
    }

    func close() { socket.close() }

    private func run<T>(_ body: () throws -> T) rethrows -> T {
        isClean = false
        let value = try body()
        isClean = true
        return value
    }

    // MARK: stat

    /// What `lstat` says of a path, or `nil` when there is nothing there (adbd answers zeros for a path it cannot stat).
    func stat(_ path: String) throws -> SyncStat? {
        try run {
            if usesV2 {
                try sendRequest("LST2", path)
                let reply = try readFrame(fixed: 72, expected: "LST2")
                guard reply[0..<4].elementsEqual("LST2".utf8) else { throw try unexpected(reply, expected: "LST2") }
                let error = reply.le32(4)
                if error != 0 {
                    if error == 2 || error == 20 { return nil }
                    throw AdbError.deviceError(error)
                }
                let mode = reply.le32(24)
                return mode == 0 ? nil : SyncStat(mode: mode, size: reply.le64(40), modified: Int64(bitPattern: reply.le64(56)))
            }
            try sendRequest("STAT", path)
            let reply = try readFrame(fixed: 16, expected: "STAT")
            guard reply[0..<4].elementsEqual("STAT".utf8) else { throw try unexpected(reply, expected: "STAT") }
            let mode = reply.le32(4)
            return mode == 0 ? nil : SyncStat(mode: mode, size: UInt64(reply.le32(8)), modified: Int64(reply.le32(12)))
        }
    }

    // MARK: list

    /// The items of a folder with their attributes, `.` and `..` left out. A folder that is not there, or that cannot be
    /// opened, comes back empty: adbd gives no way to tell (the caller asks `stat`, and a shell, when it matters).
    func list(_ path: String) throws -> [SyncDirectoryEntry] {
        try run {
            var entries: [SyncDirectoryEntry] = []
            if usesV2 {
                try sendRequest("LIS2", path)
                var frames = 0
                var nameBytes = 0
                while true {
                    let head = try readFrame(fixed: 76, expected: "DNT2")
                    if head[0..<4].elementsEqual("DONE".utf8) { break }
                    guard head[0..<4].elementsEqual("DNT2".utf8) else { throw try unexpected(head, expected: "DNT2") }
                    let nameLength = Int(head.le32(72))
                    guard nameLength <= Self.maxPathBytes else { throw AdbError.protocolViolation("a name of \(nameLength) bytes") }
                    frames += 1
                    nameBytes += nameLength
                    try checkListingSize(frames: frames, nameBytes: nameBytes)
                    let name = try socket.readBytes(nameLength)
                    if head.le32(4) != 0 { continue }
                    let mode = head.le32(24)
                    append(&entries, name: name, stat: SyncStat(mode: mode, size: head.le64(40), modified: Int64(bitPattern: head.le64(56))))
                }
                return entries
            }
            try sendRequest("LIST", path)
            var frames = 0
            var nameBytes = 0
            while true {
                let head = try readFrame(fixed: 20, expected: "DENT")
                if head[0..<4].elementsEqual("DONE".utf8) { break }
                guard head[0..<4].elementsEqual("DENT".utf8) else { throw try unexpected(head, expected: "DENT") }
                let nameLength = Int(head.le32(16))
                guard nameLength <= Self.maxPathBytes else { throw AdbError.protocolViolation("a name of \(nameLength) bytes") }
                frames += 1
                nameBytes += nameLength
                try checkListingSize(frames: frames, nameBytes: nameBytes)
                var name = try socket.readBytes(nameLength)
                if name.last == 0 { name.removeLast() }   // older adb counted a zero in the name
                append(&entries, name: name, stat: SyncStat(mode: head.le32(4), size: UInt64(head.le32(8)), modified: Int64(head.le32(12))))
            }
            return entries
        }
    }

    private func checkListingSize(frames: Int, nameBytes: Int) throws {
        guard frames <= maxListingEntries, nameBytes <= Self.maxListingNameBytes else {
            throw AdbError.protocolViolation("a listing of more than \(maxListingEntries) entries")
        }
    }

    private func append(_ entries: inout [SyncDirectoryEntry], name: [UInt8], stat: SyncStat) {
        let text = String(decoding: name, as: UTF8.self)
        if text == "." || text == ".." || text.isEmpty { return }
        entries.append(SyncDirectoryEntry(name: text, stat: stat))
    }

    // MARK: receive

    /// Streams a file to `sink`, one chunk at a time. A path that cannot be read answers with `refused(reason)`.
    func receive(_ path: String, sink: (UnsafeRawBufferPointer) throws -> Void) throws {
        try run {
            try sendRequest("RECV", path)
            var buffer = [UInt8](repeating: 0, count: Self.maxDataBytes)
            while true {
                let head = try readFrame(fixed: 8, expected: "DATA")
                if head[0..<4].elementsEqual("DONE".utf8) { return }
                guard head[0..<4].elementsEqual("DATA".utf8) else { throw try unexpected(head, expected: "DATA") }
                let length = Int(head.le32(4))
                guard length <= Self.maxDataBytes else { throw AdbError.protocolViolation("a data frame of \(length) bytes") }
                try buffer.withUnsafeMutableBytes { pointer in
                    try socket.readFully(into: pointer.baseAddress!, count: length)
                    try sink(UnsafeRawBufferPointer(rebasing: pointer[0..<length]))
                }
            }
        }
    }

    // MARK: send

    /// Writes a file: `read` fills the buffer with up to its capacity of bytes and returns how many (0 at the end).
    func send(_ path: String, mode: UInt32, modified: UInt32, read: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        try run {
            do {
                try sendRequest("SEND", "\(path),\(mode)")
                try stream(read)
                var done: [UInt8] = Array("DONE".utf8)
                done.appendLE32(modified)
                try socket.write(done)
            } catch AdbError.connectionLost(let reason) {
                // adbd answers `FAIL` at once for a file it cannot create and hangs up, while the data is still on its way
                do { _ = try readFrame(fixed: 8, expected: "OKAY") } catch let failure as AdbError {
                    if case .refused = failure { throw failure }
                } catch {}
                throw AdbError.connectionLost(reason)
            }
            let reply = try readFrame(fixed: 8, expected: "OKAY")
            if reply[0..<4].elementsEqual("OKAY".utf8) { return }
            throw try unexpected(reply, expected: "OKAY")
        }
    }

    /// Cuts the file into `DATA` frames, up to four of them in one write.
    private func stream(_ read: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        let frames = 4
        var out = [UInt8](repeating: 0, count: frames * (Self.maxDataBytes + 8))
        var source = [UInt8](repeating: 0, count: Self.maxDataBytes)
        var finished = false
        while !finished {
            var used = 0
            for _ in 0..<frames {
                let got = try source.withUnsafeMutableBytes { try read($0) }
                if got == 0 { finished = true; break }
                var head: [UInt8] = Array("DATA".utf8)
                head.appendLE32(UInt32(got))
                out.replaceSubrange(used..<(used + 8), with: head)
                out.replaceSubrange((used + 8)..<(used + 8 + got), with: source[0..<got])
                used += 8 + got
            }
            if used > 0 { try out.withUnsafeBytes { try socket.write(UnsafeRawBufferPointer(rebasing: $0[0..<used])) } }
        }
    }

    // MARK: frames

    private func sendRequest(_ id: String, _ path: String) throws {
        let bytes = Array(path.utf8)
        guard bytes.count <= Self.maxPathBytes else { throw AdbError.pathTooLong(path) }
        var message = Array(id.utf8)
        message.appendLE32(UInt32(bytes.count))
        message.append(contentsOf: bytes)
        try socket.write(message)
    }

    /// A frame of `fixed` bytes (its id first). A `FAIL` is shorter than that, so the first eight bytes come first and the
    /// rest only when the frame is not one.
    private func readFrame(fixed: Int, expected: String) throws -> [UInt8] {
        var head = try socket.readBytes(8)
        if head[0..<4].elementsEqual("FAIL".utf8) { throw try unexpected(head, expected: expected) }
        if fixed > 8 { head.append(contentsOf: try socket.readBytes(fixed - 8)) }
        return head
    }

    /// The error of a frame that was not the one expected: a `FAIL` carries its reason, read out.
    private func unexpected(_ head: [UInt8], expected: String) throws -> AdbError {
        if head[0..<4].elementsEqual("FAIL".utf8) {
            let length = Int(head.count >= 8 ? head.le32(4) : 0)
            guard length <= 64 * 1024 else { return .protocolViolation("a failure message of \(length) bytes") }
            let reason = String(decoding: try socket.readBytes(length), as: UTF8.self)
            return .refused(reason.isEmpty ? "the request was refused" : reason)
        }
        return .protocolViolation("expected \(expected), got \(String(decoding: head[0..<4], as: UTF8.self))")
    }
}
