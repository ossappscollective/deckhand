import Darwin
import Foundation
import Synchronization

public enum NFSMountError: LocalizedError, Equatable, Sendable {
    case failed(String)
    case notEmpty(String)

    public var errorDescription: String? {
        switch self {
        case .failed(let reason): reason
        case .notEmpty(let path): "\(path) is not an empty folder"
        }
    }
}

/// The mount path of every running server, by port: `NFSMount` mounts `127.0.0.1:<path>` without its callers having to carry it.
///
/// A path is `/` and 32 random hex digits (the secret of the server), and then, for a server that has a name for its volume, `/` and
/// that name. Finder and the mount table name a network volume after the last component of the path it was mounted from, so the name
/// is what the user sees; only the first component is a secret.
enum NFSMountPaths {
    private static let paths = Mutex<[UInt16: String]>([:])

    /// What a volume is called when the name it was given has nothing left once it is cleaned.
    static let fallbackName = "Android"
    /// The longest name of a volume, in UTF-8 bytes (a path component of a mount source is far from the 255 a file name may have).
    static let maxNameBytes = 120

    /// 16 random bytes in hex: what only the process that started the server (and the kernel mount it makes) knows.
    static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return "/" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// A device name as the last component of a mount path: no `/` (it becomes `-`), no NUL or other control characters or line breaks
    /// (they become spaces), no spaces around it, `.` and `..` do not name anything, at most `maxNameBytes` bytes of whole
    /// characters, and `Android` when nothing is left. Everything else stays as the device spelled it: spaces, quotes, accents, emoji.
    static func sanitizedName(_ raw: String) -> String {
        var cleaned = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "/": cleaned.append("-")
            case _ where scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}": cleaned.append(" ")
            default: cleaned.append(scalar)
            }
        }
        var name = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        if name.utf8.count > maxNameBytes {
            var kept = ""
            for character in name {
                if kept.utf8.count + String(character).utf8.count > maxNameBytes { break }
                kept.append(character)
            }
            name = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return name.isEmpty || name == "." || name == ".." ? fallbackName : name
    }

    /// `/<token>/<name>`: the path to mount.
    static func volumePath(token: String, name: String) -> String { token + "/" + name }

    static func register(_ path: String, port: UInt16) { paths.withLock { $0[port] = path } }

    static func unregister(port: UInt16, path: String) {
        paths.withLock { if $0[port] == path { $0[port] = nil } }
    }

    static func path(forPort port: UInt16) -> String? { paths.withLock { $0[port] } }

    /// The mount sources of this server, and nothing else the user mounted from the loopback address (a folder of their own exported
    /// there is never taken for a Deckhand drive): `127.0.0.1:/` (an open export), `127.0.0.1:/` and the 32 hex digits of a mount path,
    /// and that with `/` and a name that has no `/` in it.
    static func isOurSource(_ source: String, host: String) -> Bool {
        let prefix = Array((host + ":/").utf8)
        let bytes = Array(source.utf8)
        guard bytes.count >= prefix.count, bytes.starts(with: prefix) else { return false }
        let rest = bytes[prefix.count...]
        if rest.isEmpty { return true }
        guard rest.count >= 32, rest.prefix(32).allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else { return false }
        let after = rest.dropFirst(32)
        if after.isEmpty { return true }
        guard after.first == UInt8(ascii: "/") else { return false }
        return !after.dropFirst().contains(UInt8(ascii: "/"))
    }
}

/// Putting an `NFSServer` on the Mac as a drive: the `mount_nfs` command that works for a normal user, and what is needed to find
/// and remove a mount that a dead server left behind. Verified on macOS 27 (see `arguments`).
public enum NFSMount {
    public struct Options: Equatable, Sendable {
        /// Mounted read only (also the export's `readOnly`: the two should agree).
        public var readOnly = false
        /// `false` adds `nobrowse`, which keeps the volume out of Finder's sidebar and desktop (it is still in the file system).
        public var browsable = true
        /// A soft mount fails calls with `ETIMEDOUT` after about ten seconds without an answer; a hard one makes every process that
        /// touches the volume wait for the server for ever (and Finder with it).
        public var soft = true
        /// rsize and wsize (the export's `maxTransferSize` is 1 MiB).
        public var transferSize = 1 << 20

        public init() {}
    }

    public static let mountExecutable = "/sbin/mount_nfs"
    public static let host = "127.0.0.1"

    /// The arguments for `/sbin/mount_nfs` (no `sudo`: a user can mount on a folder they own).
    ///
    /// What each option is for, as found on macOS 27 by mounting a server of this package as a normal user:
    /// - `vers=3,tcp`: the only protocol the server speaks; without `vers=3` the client still negotiates down from 4.
    /// - `port=N,mountport=N`: the server has no portmapper, and without `mountport` the mount fails with "Connection refused".
    /// - `noresvport`: the default for users; `resvport` fails with "Operation not permitted" without root.
    /// - `locallocks`: `flock` and `fcntl` locks work on the volume, kept on the Mac (`nolocks` makes them fail with ENOTSUP, and
    ///   neither option makes them fail with ENOLCK because there is no lock manager to ask).
    /// - `soft,intr`: a call fails (ETIMEDOUT, after 8 to 13 seconds) when the server is dead or frozen, instead of hanging for ever;
    ///   `mutejukebox` keeps the "not responding" dialog away while a long upload makes COMMIT answer "try again".
    /// - `rsize,wsize`: the client takes up to 1 MiB (`dsize` stays 32 KiB).
    /// - `rdirplus`: listings carry the attributes (already the default). `nfc`: names go to the server in NFC, as Android has them.
    /// - `noatime`: reads do not write access times.
    /// - Not used: `nobrowse` (we want the volume in Finder), `actimeo` (attributes are cached 5 to 60 seconds by default, the server
    ///   changes them with its own writes, and a phone changing a file behind our back shows up that late).
    ///
    /// The server to mount is `127.0.0.1:` and the mount path of the server of that `port` (`/` when none runs here): `/<token>/<name>`.
    /// Finder (and `statfs`) name a network volume after the last component of that source, so the name is what the user sees, and
    /// the folder it is mounted on can be called anything. (When the source ended in the token, the volume was called by the token.)
    public static func arguments(port: UInt16, mountPoint: String, options: Options = Options()) -> [String] {
        var list = [
            "vers=3", "tcp", "port=\(port)", "mountport=\(port)", "noresvport", "locallocks",
            options.soft ? "soft" : "hard", "intr", "mutejukebox",
            "rsize=\(options.transferSize)", "wsize=\(options.transferSize)", "rdirplus", "nfc", "noatime",
        ]
        if options.readOnly { list.append("rdonly") }
        if !options.browsable { list.append("nobrowse") }
        return ["-o", list.joined(separator: ","), "\(host):\(NFSMountPaths.path(forPort: port) ?? "/")", mountPoint]
    }

    /// Makes `mountPoint` (and its parents) if needed. It must end up an empty folder that nothing is mounted on.
    public static func prepareMountPoint(_ mountPoint: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: mountPoint.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue, (try? FileManager.default.contentsOfDirectory(atPath: mountPoint.path))?.isEmpty == true,
                  !loopbackMounts().contains(where: { $0.mountPoint == mountPoint.path })
            else { throw NFSMountError.notEmpty(mountPoint.path) }
        } else {
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        }
    }

    /// Mounts the server on `mountPoint` (see `prepareMountPoint`), waiting for `mount_nfs`.
    public static func mount(port: UInt16, at mountPoint: URL, options: Options = Options()) async throws {
        let result = await run(mountExecutable, arguments(port: port, mountPoint: mountPoint.path, options: options), timeout: 45)
        guard result.status == 0 else {
            let message = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NFSMountError.failed(message.isEmpty ? "mount_nfs failed (\(result.status))" : message)
        }
    }

    /// Unmounts `mountPoint`: `umount`, then (a volume in use) `umount -f` and `diskutil unmount force`, none of which needs root for a
    /// mount of the user's own. Works on the mount of a dead server too. Returns whether nothing is mounted there any more.
    @discardableResult
    public static func unmount(at mountPoint: String) async -> Bool {
        for command in [("/sbin/umount", [mountPoint]), ("/sbin/umount", ["-f", mountPoint]), ("/usr/sbin/diskutil", ["unmount", "force", mountPoint])] {
            if !isMounted(mountPoint) { return true }
            _ = await run(command.0, command.1, timeout: 30)
        }
        return !isMounted(mountPoint)
    }

    // MARK: Finding mounts

    public struct MountedVolume: Equatable, Sendable {
        public var mountPoint: String
        /// What `mount` prints before `on`: `127.0.0.1:/`, the mount path of the server and the name of the volume.
        public var source: String
    }

    /// Whether a mount source (`f_mntfromname`) is one of this server's volumes: see `NFSMountPaths.isOurSource`.
    public static func isOurSource(_ source: String) -> Bool { NFSMountPaths.isOurSource(source, host: host) }

    /// Whether a mounted file system (`f_fstypename` and `f_mntfromname` of `statfs`) is a volume of this server.
    public static func isOurVolume(fileSystemType: String, source: String) -> Bool {
        fileSystemType == "nfs" && isOurSource(source)
    }

    /// The NFS mounts of this server (`isOurSource`), from `getfsstat` (which does not wait for a server: `mount` and `df` on a dead hard mount can).
    /// Mounts of this server are a subset: look at `port(ofMountAt:)`, or at the mount points the app made.
    public static func loopbackMounts() -> [MountedVolume] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let buffer = UnsafeMutablePointer<statfs>.allocate(capacity: Int(count))
        defer { buffer.deallocate() }
        let filled = getfsstat(buffer, Int32(MemoryLayout<statfs>.stride * Int(count)), MNT_NOWAIT)
        guard filled > 0 else { return [] }
        var out: [MountedVolume] = []
        for index in 0..<Int(filled) {
            var entry = buffer[index]
            let type = withUnsafePointer(to: &entry.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            let source = withUnsafePointer(to: &entry.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
            }
            guard isOurVolume(fileSystemType: type, source: source) else { continue }
            let point = withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
            }
            out.append(MountedVolume(mountPoint: point, source: source))
        }
        return out
    }

    public static func isMounted(_ mountPoint: String) -> Bool {
        loopbackMounts().contains { $0.mountPoint == mountPoint }
    }

    /// The server port a mount was made with, read from `nfsstat -m` (a few seconds at most; `nil` when it is not known).
    public static func port(ofMountAt mountPoint: String) async -> UInt16? {
        let result = await run("/usr/bin/nfsstat", ["-m", mountPoint], timeout: 5)
        guard result.status == 0 else { return nil }
        return port(fromNFSStat: result.output)
    }

    /// The `port=N` of the `nfsstat -m` report of one mount. The report starts with `<mount point> from <server>:<path>` (a name the
    /// user or a device chose, so it can say anything, `port=1` and line breaks included) and then, for the mount options it was
    /// asked for and the ones it got, lines such as `     NFS parameters: vers=3,tcp,port=2049,soft`. Only the first parameter line
    /// of the last `Current mount parameters:` block is read (the path further down it ends with the name of the volume), and only a
    /// whole `port=` option of it: nothing a name says can move the port.
    static func port(fromNFSStat output: String) -> UInt16? {
        var parameters: Substring?
        var inCurrent = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("-- ") {
                inCurrent = trimmed.hasPrefix("-- Current mount parameters:")
                if inCurrent { parameters = nil }
            } else if inCurrent, parameters == nil, trimmed.hasPrefix("NFS parameters:") {
                parameters = trimmed.dropFirst("NFS parameters:".count)
            }
        }
        guard let parameters else { return nil }
        var found: UInt16?
        for option in parameters.split(separator: ",") {
            let option = option.trimmingCharacters(in: .whitespaces)
            guard option.hasPrefix("port="), let port = UInt16(option.dropFirst("port=".count)) else { continue }
            if let found, found != port { return nil }
            found = port
        }
        return found
    }

    /// Whether something accepts connections on `127.0.0.1:port`.
    public static func isListening(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    // MARK: Processes

    static func run(_ executable: String, _ arguments: [String], timeout: Double) async -> (status: Int32, output: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            let reader = DispatchQueue(label: "nfs-mount-run")
            reader.async {
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (127, error.localizedDescription))
                    return
                }
                let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                killer.cancel()
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
