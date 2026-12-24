import Darwin
import DriveKit
import Foundation

/// An Android device or emulator, seen through adb: attributes, listings and whole files over the sync protocol on
/// connections to the adb server's socket (about a millisecond an operation on USB, where the adb command line costs
/// a hundred), ranged reads and changes through short commands on the device.
///
/// Every path is an absolute device path (`/storage/emulated/0/DCIM`). Given a `root`, paths outside it are refused, so a
/// mount of one folder cannot reach the rest of the device (the check is on the text of the path, `..` resolved: a link
/// inside the root can still point out of it).
public final class AndroidDeviceFileSystem: DeviceFileSystem {
    public let serial: String
    public let root: String?
    private let client: AdbClient
    private let sizeLookup = SizeLookup()

    public init(serial: String, root: String? = nil, options: AdbOptions = AdbOptions()) {
        self.serial = serial
        self.root = root.flatMap(DevicePath.normalize)
        client = AdbClient(serial: serial, options: options)
    }

    /// Closes the connections kept for the next operation. The file system stays usable: it connects again when needed.
    public func close() { client.close() }

    var idleConnectionCount: Int { client.idleConnectionCount }

    // MARK: paths and errors

    private func resolve(_ path: String) throws -> String {
        guard let clean = DevicePath.normalize(path) else { throw DeviceFileSystemError.failed("\(path) is not an absolute device path") }
        if let root, !DevicePath.isInside(clean, root: root) { throw DeviceFileSystemError.permissionDenied(path) }
        return clean
    }

    /// Runs an operation and tells its failures in `DeviceFileSystemError`; a cancelled task stays cancelled.
    private func translate<T>(_ path: String, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as AdbError {
            throw Self.describe(error, serial: serial, path: path)
        }
    }

    static func describe(_ error: AdbError, serial: String, path: String) -> DeviceFileSystemError {
        switch error {
        case .serverUnreachable(let reason): .failed("The adb server does not answer (\(reason))")
        case .refused(let reason): DeviceErrno.map(reason, path: path) ?? .failed("\(path): \(reason)")
        case .deviceGone: .deviceGone(serial)
        case .connectionLost(let reason): .failed("The connection to the device was lost (\(reason))")
        case .timeout: .failed("The device did not answer in time")
        case .protocolViolation(let detail): .failed("adb answered something unexpected (\(detail))")
        case .pathTooLong: .failed("\(path) is too long for adb")
        case .deviceError(let code): DeviceErrno.map(errno: code, path: path)
        case .commandFailed(_, let message): DeviceErrno.map(message, path: path) ?? .failed(message)
        }
    }

    private static func commandError(_ result: ShellResult, path: String) -> DeviceFileSystemError {
        let text = result.errorText
        return DeviceErrno.map(text, path: path) ?? .failed(text.isEmpty ? "\(path): the device's command failed (\(result.status))" : text)
    }

    // MARK: reading

    public func attributes(at path: String) async throws -> RemoteFileAttributes? {
        let path = try resolve(path)
        return try await translate(path) {
            try await client.perform { [client, lookup = sizeLookup] token -> RemoteFileAttributes? in
                let (found, usesV2) = try client.runSync(token) { session in (try session.stat(path), session.usesV2) }
                guard var attributes = found?.attributes else { return nil }
                // the first version of the protocol says a size modulo 2^32: a file of 4 GiB or more is asked about in another way
                if !usesV2, attributes.kind == .file,
                   let size = Self.largeSizes(client, lookup, token, ShellCommands.largeFiles(path, depth: 0))[path] {
                    attributes.size = size
                }
                return attributes
            }
        }
    }

    /// The sizes `ShellCommands.largeFiles` finds. A device without `find` or `wc -c` says nothing, and the sizes stay as the protocol gave them.
    private static func largeSizes(_ client: AdbClient, _ lookup: SizeLookup, _ token: AdbOperationToken, _ command: String) -> [String: UInt64] {
        guard lookup.isWorking else { return [:] }
        do {
            let result = try client.runShell(command, token: token)
            // 127: the device has no such command; asking again would only cost a round trip each time
            if result.status == 127 { lookup.giveUp() }
            return result.status == 0 ? ShellCommands.parseLargeFiles(String(decoding: result.output, as: UTF8.self)) : [:]
        } catch {
            // a device that cannot say (a cancelled task is told at the next call)
            return [:]
        }
    }

    private enum Listing: Sendable {
        case entries([RemoteEntry])
        case missing
        case notDirectory
    }

    public func list(_ path: String) async throws -> [RemoteEntry] {
        let path = try resolve(path)
        let outcome = try await translate(path) {
            try await client.perform { [client, lookup = sizeLookup] token -> Listing in
                let (found, empty, usesV2) = try client.runSync(token) { session -> ([SyncDirectoryEntry], SyncStat?, Bool) in
                    let entries = try session.list(path)
                    // adbd answers the same for an empty folder and for none: ask which it is
                    return (entries, try entries.isEmpty ? session.stat(path) : nil, session.usesV2)
                }
                if found.isEmpty {
                    guard let stat = empty else { return .missing }
                    if stat.mode & UnixMode.typeMask != UnixMode.directory && stat.mode & UnixMode.typeMask != UnixMode.symlink {
                        return .notDirectory
                    }
                    // ... and a folder the shell may not open answers like an empty one too: an empty listing that is really a refusal
                    // would show as every file gone
                    let opened = try client.runShell(ShellCommands.openFolder(path), token: token)
                    if opened.status != 0, let refusal = DeviceErrno.map(opened.errorText, path: path) { throw refusal }
                }
                var entries = found.map { RemoteEntry(name: $0.name, attributes: $0.stat.attributes) }
                if !usesV2, entries.contains(where: { $0.attributes.kind == .file }) {
                    let sizes = Self.largeSizes(client, lookup, token, ShellCommands.largeFiles(path, depth: 1))
                    if !sizes.isEmpty {
                        for index in entries.indices where entries[index].attributes.kind == .file {
                            if let size = sizes[DevicePath.join(path, entries[index].name)] { entries[index].attributes.size = size }
                        }
                    }
                }
                return .entries(entries)
            }
        }
        switch outcome {
        case .entries(let entries): return entries
        case .missing: throw DeviceFileSystemError.notFound(path)
        case .notDirectory: throw DeviceFileSystemError.notADirectory(path)
        }
    }

    /// The bytes `offset ..< offset + length` of a file, fewer at its end. Read by `dd` in whole blocks (the one form every
    /// Android has) from the block that holds `offset`, and trimmed here: the sync protocol cannot start in the middle of a
    /// file, and streaming from its start to a late offset costs seconds.
    ///
    /// One call returns at most `maxReadLength` bytes (a mount reads in pieces of a megabyte or so): the answer is held whole.
    public func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        let path = try resolve(path)
        guard length > 0, offset <= Self.maxOffset else { return Data() }
        let length = min(length, Self.maxReadLength)
        let blockSize = Self.blockSize(offset: offset, length: length)
        let firstBlock = offset / UInt64(blockSize)
        let skipped = Int(offset - firstBlock * UInt64(blockSize))
        let blocks = (skipped + length + blockSize - 1) / blockSize
        let command = ShellCommands.readBlocks(path, blockSize: blockSize, skipBlocks: firstBlock, count: blocks)
        let (result, data) = try await translate(path) {
            try await client.perform { [client] token in
                let collected = Collector()
                let result = try client.streamShell(command, token: token, maxOutput: blocks * blockSize + 64 * 1024) { collected.append($0) }
                return (result, collected.data)
            }
        }
        guard result.status == 0 else { throw Self.commandError(result, path: path) }
        guard data.count > skipped else { return Data() }
        return data.subdata(in: skipped..<min(data.count, skipped + length))
    }

    static let maxReadLength = 256 << 20
    /// No file is this long (`dd` refuses offsets past 2^63 as well).
    static let maxOffset: UInt64 = 1 << 62

    /// A block size that keeps the work of `dd` small: big blocks for the aligned megabyte reads of a cache, 64 KiB otherwise.
    static func blockSize(offset: UInt64, length: Int) -> Int {
        let megabyte = 1 << 20
        return length >= megabyte && offset % UInt64(megabyte) == 0 ? megabyte : 64 * 1024
    }

    public func readLink(_ path: String) async throws -> String {
        let path = try resolve(path)
        let result = try await command(ShellCommands.readLink(path), path: path)
        var target = String(decoding: result.output, as: UTF8.self)
        if target.hasSuffix("\n") { target.removeLast() }
        guard !target.isEmpty else { throw DeviceFileSystemError.failed("\(path) is not a symbolic link") }
        return target
    }

    public func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        let path = try resolve(path)
        let result = try await command(ShellCommands.usage(path), path: path)
        guard let usage = ShellCommands.parseUsage(String(decoding: result.output, as: UTF8.self)) else {
            throw DeviceFileSystemError.failed("The device's df gave no size for \(path)")
        }
        return usage
    }

    // MARK: whole files

    public func download(_ path: String, to destination: URL) async throws {
        let path = try resolve(path)
        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".deckhand-\(UUID().uuidString.prefix(8)).part")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard descriptor >= 0 else { throw DeviceFileSystemError.failed("Cannot create \(temporary.path): \(String(cString: strerror(errno)))") }
        var finished = false
        defer {
            if descriptor >= 0 { Darwin.close(descriptor) }
            if !finished { unlink(temporary.path) }
        }
        try await translate(path) {
            try await client.withSync { session in
                // a second try on a fresh connection starts the file again
                ftruncate(descriptor, 0)
                lseek(descriptor, 0, SEEK_SET)
                try session.receive(path) { chunk in
                    var done = 0
                    while done < chunk.count {
                        let wrote = Darwin.write(descriptor, chunk.baseAddress! + done, chunk.count - done)
                        if wrote < 0 {
                            if errno == EINTR { continue }
                            throw AdbError.refused(String(cString: strerror(errno)))
                        }
                        done += wrote
                    }
                }
            }
        }
        guard rename(temporary.path, destination.path) == 0 else {
            throw DeviceFileSystemError.failed("Cannot move the copy into place: \(String(cString: strerror(errno)))")
        }
        finished = true
    }

    private enum Upload: Sendable {
        case sent
        case targetIsDirectory
        case parentMissing
    }

    public func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        let path = try resolve(path)
        let descriptor = Darwin.open(source.path, O_RDONLY)
        guard descriptor >= 0 else { throw DeviceFileSystemError.failed("Cannot read \(source.path): \(String(cString: strerror(errno)))") }
        defer { Darwin.close(descriptor) }
        let temporary = DevicePath.join(DevicePath.parent(of: path), ".deckhand-upload-\(UUID().uuidString.prefix(8))")
        let mode = UnixMode.regular | UInt32(permissions & 0o7777)
        let stamp = UInt32(clamping: Int64((modified ?? Date()).timeIntervalSince1970))
        let outcome: Upload
        do {
            outcome = try await translate(path) {
                try await client.withSync { session -> Upload in
                    if let target = try session.stat(path), target.mode & UnixMode.typeMask == UnixMode.directory { return .targetIsDirectory }
                    // adbd makes the folders on the way itself; a mount must not
                    guard let parent = try session.stat(DevicePath.parent(of: path)),
                          parent.mode & UnixMode.typeMask == UnixMode.directory || parent.mode & UnixMode.typeMask == UnixMode.symlink else {
                        return .parentMissing
                    }
                    lseek(descriptor, 0, SEEK_SET)
                    try session.send(temporary, mode: mode, modified: stamp) { buffer in
                        while true {
                            let got = Darwin.read(descriptor, buffer.baseAddress!, buffer.count)
                            if got >= 0 { return got }
                            if errno != EINTR { throw AdbError.refused(String(cString: strerror(errno))) }
                        }
                    }
                    return .sent
                }
            }
        } catch {
            await discard(temporary)
            throw error
        }
        if outcome == .targetIsDirectory { throw DeviceFileSystemError.isADirectory(path) }
        if outcome == .parentMissing { throw DeviceFileSystemError.notFound(DevicePath.parent(of: path)) }
        do {
            _ = try await command(ShellCommands.move(temporary, to: path), path: path)
        } catch {
            await discard(temporary)
            throw error
        }
    }

    /// Removes the half-way file of an upload that did not finish; nothing to do about a failure here. It runs as a task of
    /// its own: an upload is most often left half way by a cancel, and a cancelled task cannot run a command.
    private func discard(_ temporary: String) async {
        await Task.detached { [self] in
            _ = try? await command(ShellCommands.removeFileIfThere(temporary), path: temporary)
        }.value
    }

    // MARK: changes

    public func makeDirectory(_ path: String) async throws {
        let path = try resolve(path)
        _ = try await command(ShellCommands.makeDirectory(path), path: path)
    }

    public func remove(_ path: String) async throws {
        let path = try resolve(path)
        let outcome: ShellResult? = try await translate(path) {
            try await client.perform { [client] token in
                guard let stat = try client.runSync(token, { try $0.stat(path) }) else { return nil }
                let isDirectory = stat.mode & UnixMode.typeMask == UnixMode.directory
                return try client.runShell(isDirectory ? ShellCommands.removeDirectory(path) : ShellCommands.removeFile(path), token: token)
            }
        }
        guard let result = outcome else { throw DeviceFileSystemError.notFound(path) }
        guard result.status == 0 else { throw Self.commandError(result, path: path) }
    }

    private enum Moved: Sendable {
        case ran(ShellResult)
        case destinationTaken
    }

    public func move(_ path: String, to destination: String) async throws {
        let path = try resolve(path)
        let destination = try resolve(destination)
        if path == destination { return }
        // The device does not tell `File.txt` from `file.txt`: its answer for the destination of a rename that changes only the case
        // is the item itself, which neither is a collision nor, for `mv`, a rename.
        let caseOnly = path.lowercased() == destination.lowercased()
        let outcome: Moved = try await translate(path) {
            try await client.perform { [client] token -> Moved in
                let target = try client.runSync(token) { try $0.stat(destination) }
                if caseOnly, target != nil { return try Self.renameThroughTemporary(client, token, path, destination) }
                // `mv` into a folder puts the item inside it: a rename must not turn into that
                if let target, target.mode & UnixMode.typeMask == UnixMode.directory { return .destinationTaken }
                return .ran(try client.runShell(ShellCommands.move(path, to: destination), token: token))
            }
        }
        guard case .ran(let result) = outcome else { throw DeviceFileSystemError.alreadyExists(destination) }
        guard result.status == 0 else { throw Self.commandError(result, path: path) }
    }

    /// A rename that changes only the case goes by a name of its own: the item is moved away, and when the destination is still
    /// there it was another item (the storage tells the cases apart), and the item goes back.
    private static func renameThroughTemporary(_ client: AdbClient, _ token: AdbOperationToken, _ path: String, _ destination: String) throws -> Moved {
        let temporary = DevicePath.join(DevicePath.parent(of: path), ".deckhand-rename-\(UUID().uuidString.prefix(8))")
        let away = try client.runShell(ShellCommands.move(path, to: temporary), token: token)
        guard away.status == 0 else { return .ran(away) }
        func putBack() { _ = try? client.runShell(ShellCommands.move(temporary, to: path), token: token) }
        do {
            if try client.runSync(token, { try $0.stat(destination) }) != nil {
                putBack()
                return .destinationTaken
            }
            let final = try client.runShell(ShellCommands.move(temporary, to: destination), token: token)
            if final.status != 0 { putBack() }
            return .ran(final)
        } catch {
            putBack()
            throw error
        }
    }

    public func setModified(_ path: String, to date: Date) async throws {
        let path = try resolve(path)
        // `touch -c` says nothing about a file that is not there
        let outcome: ShellResult? = try await translate(path) {
            try await client.perform { [client] token in
                guard try client.runSync(token, { try $0.stat(path) }) != nil else { return nil }
                return try client.runShell(ShellCommands.setModified(path, to: date), token: token)
            }
        }
        guard let result = outcome else { throw DeviceFileSystemError.notFound(path) }
        guard result.status == 0 else { throw Self.commandError(result, path: path) }
    }

    public func setPermissions(_ path: String, to permissions: UInt16) async throws {
        let path = try resolve(path)
        _ = try await command(ShellCommands.permissions(path, permissions), path: path)
    }

    // MARK: commands

    /// Runs one command and fails with the device's own words when it exits with an error.
    private func command(_ text: String, path: String) async throws -> ShellResult {
        let result = try await translate(path) {
            try await client.perform { [client] token in try client.runShell(text, token: token) }
        }
        guard result.status == 0 else { throw Self.commandError(result, path: path) }
        return result
    }
}

/// Whether the device can say the real size of a big file (`find` and `wc`): it is asked until it turns out it cannot.
private final class SizeLookup: @unchecked Sendable {
    private let lock = NSLock()
    private var working = true
    var isWorking: Bool { lock.withLock { working } }
    func giveUp() { lock.withLock { working = false } }
}

/// Gathers the output of a command that arrives in pieces.
private final class Collector: @unchecked Sendable {
    // used by one thread (the one that reads the socket), then read once after it finished
    private(set) var data = Data()
    func append(_ more: Data) { data.append(more) }
}
