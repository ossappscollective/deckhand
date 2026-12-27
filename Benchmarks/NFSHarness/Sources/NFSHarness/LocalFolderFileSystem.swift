import Darwin
import DriveKit
import Foundation

/// A `DeviceFileSystem` that is a folder of this Mac, with the behaviour of the adb one: a missing path has no attributes, a folder is
/// removed only when empty, a move over a file replaces it, and an upload replaces the file as a whole.
struct LocalFolderFileSystem: DeviceFileSystem {
    let root: String

    init(root: URL) {
        var path = root.standardizedFileURL.resolvingSymlinksInPath().path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        self.root = path
    }

    /// A device path (`/a/b`) is a path below the folder.
    private func local(_ path: String) -> String {
        path == "/" ? root : root + path
    }

    private func fail(_ code: Int32, _ path: String) -> DeviceFileSystemError {
        switch code {
        case ENOENT: .notFound(path)
        case ENOTDIR: .notADirectory(path)
        case EISDIR: .isADirectory(path)
        case EEXIST: .alreadyExists(path)
        case ENOTEMPTY: .notEmpty(path)
        case EACCES, EPERM: .permissionDenied(path)
        case ENOSPC: .noSpace
        default: .failed("\(path): \(String(cString: strerror(code)))")
        }
    }

    private func attributes(of info: stat) -> RemoteFileAttributes {
        let kind: RemoteFileAttributes.Kind =
            switch info.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symlink
            default: .other
            }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return RemoteFileAttributes(
            kind: kind, size: UInt64(max(0, info.st_size)), modified: Date(timeIntervalSince1970: seconds),
            permissions: UInt16(info.st_mode & 0o7777))
    }

    private static func times(_ date: Date) -> [timeval] {
        let value = timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)
        return [value, value]
    }

    func attributes(at path: String) async throws -> RemoteFileAttributes? {
        var info = stat()
        if lstat(local(path), &info) != 0 {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw fail(errno, path)
        }
        return attributes(of: info)
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: local(path))
        } catch {
            var info = stat()
            if lstat(local(path), &info) != 0 { throw fail(errno, path) }
            throw fail(info.st_mode & S_IFMT == S_IFDIR ? EACCES : ENOTDIR, path)
        }
        var entries: [RemoteEntry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            var info = stat()
            guard lstat(local(path) + "/" + name, &info) == 0 else { continue }
            entries.append(RemoteEntry(name: name, attributes: attributes(of: info)))
        }
        return entries
    }

    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        if Self.trace { FileHandle.standardError.write(Data("[fs] read \(path) \(offset) +\(length)\n".utf8)) }
        let fd = open(local(path), O_RDONLY)
        guard fd >= 0 else { throw fail(errno, path) }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: length)
        var done = 0
        while done < length {
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, length - done, off_t(offset) + off_t(done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw fail(errno, path)
            }
            if n == 0 { break }
            done += n
        }
        return Data(buffer[0..<done])
    }

    func readLink(_ path: String) async throws -> String {
        do {
            return try FileManager.default.destinationOfSymbolicLink(atPath: local(path))
        } catch {
            throw DeviceFileSystemError.notFound(path)
        }
    }

    func download(_ path: String, to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.copyItem(atPath: local(path), toPath: destination.path)
        } catch {
            throw DeviceFileSystemError.failed("\(path): \(error.localizedDescription)")
        }
    }

    /// `NFSHARNESS_UPLOAD_SECONDS_PER_MIB` makes an upload as slow as a phone's (30 MiB/s is 0.033), and `NFSHARNESS_TRACE=1` prints
    /// every upload and every read of what the device has, so a client that makes a server upload again and again shows.
    private static let secondsPerMiB = Double(ProcessInfo.processInfo.environment["NFSHARNESS_UPLOAD_SECONDS_PER_MIB"] ?? "") ?? 0
    private static let trace = ProcessInfo.processInfo.environment["NFSHARNESS_TRACE"] == "1"

    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        let target = local(path)
        if Self.secondsPerMiB > 0 || Self.trace {
            let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0
            if Self.trace { FileHandle.standardError.write(Data("[fs] upload \(path) \(size) bytes\n".utf8)) }
            try? await Task.sleep(for: .seconds(Self.secondsPerMiB * Double(size) / 1_048_576))
            if Self.trace { FileHandle.standardError.write(Data("[fs] uploaded \(path)\n".utf8)) }
        }
        var info = stat()
        if lstat(target, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { throw DeviceFileSystemError.isADirectory(path) }
        let parent = (target as NSString).deletingLastPathComponent
        var parentInfo = stat()
        guard stat(parent, &parentInfo) == 0 else { throw fail(errno, path) }
        // Written next to the target and renamed, so a reader never sees half of a file.
        let temporary = parent + "/.upload-\(UUID().uuidString)"
        do {
            try FileManager.default.copyItem(atPath: source.path, toPath: temporary)
        } catch {
            try? FileManager.default.removeItem(atPath: temporary)
            throw DeviceFileSystemError.failed("\(path): \(error.localizedDescription)")
        }
        chmod(temporary, mode_t(permissions))
        if let modified {
            var times = Self.times(modified)
            utimes(temporary, &times)
        }
        guard rename(temporary, target) == 0 else {
            let code = errno
            unlink(temporary)
            throw fail(code, path)
        }
    }

    func makeDirectory(_ path: String) async throws {
        guard mkdir(local(path), 0o775) == 0 else { throw fail(errno, path) }
    }

    func remove(_ path: String) async throws {
        var info = stat()
        guard lstat(local(path), &info) == 0 else { throw fail(errno, path) }
        let result = info.st_mode & S_IFMT == S_IFDIR ? rmdir(local(path)) : unlink(local(path))
        guard result == 0 else { throw fail(errno, path) }
    }

    func move(_ path: String, to destination: String) async throws {
        guard rename(local(path), local(destination)) == 0 else { throw fail(errno, path) }
    }

    func setModified(_ path: String, to date: Date) async throws {
        var times = Self.times(date)
        guard utimes(local(path), &times) == 0 else { throw fail(errno, path) }
    }

    func setPermissions(_ path: String, to permissions: UInt16) async throws {
        guard chmod(local(path), mode_t(permissions)) == 0 else { throw fail(errno, path) }
    }

    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        var info = statfs()
        guard statfs(local(path), &info) == 0 else { throw fail(errno, path) }
        let block = UInt64(info.f_bsize)
        return RemoteVolumeUsage(totalBytes: UInt64(info.f_blocks) * block, freeBytes: UInt64(info.f_bavail) * block)
    }
}
