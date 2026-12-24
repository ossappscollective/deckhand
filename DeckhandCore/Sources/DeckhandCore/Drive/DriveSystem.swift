import Darwin
import DriveNFS
import Foundation
import Synchronization

public enum DriveUnmountMethod: CaseIterable, Sendable {
    /// `umount`
    case plain
    /// `umount -f`
    case force
    /// `diskutil unmount force`
    case diskutil
}

/// An NFS volume of a Deckhand drive server (from `127.0.0.1:/<secret>/<device name>`) that the system has mounted.
public struct DriveVolume: Equatable, Sendable {
    public var mountPoint: String

    public init(mountPoint: String) {
        self.mountPoint = mountPoint
    }
}

/// Everything that touches the system's mounts. The real one runs `mount_nfs`, `umount` and `diskutil`; tests supply one that records
/// the calls, so no test mounts anything.
public protocol DriveMountRunner: Sendable {
    /// Mounts the server on `mountPoint` with the arguments of `NFSMount.arguments`. Throws when `mount_nfs` fails or does not finish.
    func mount(port: UInt16, at mountPoint: String, options: NFSMount.Options) async throws
    /// Makes one try at unmounting. It does not say whether it worked: look at `loopbackMounts()`.
    func unmount(_ mountPoint: String, method: DriveUnmountMethod) async
    /// The NFS mounts of a drive server, `NFSMount.isOurSource` (the user's other mounts, loopback ones included, are not in it).
    func loopbackMounts() async -> [DriveVolume]
    /// The server port a mount was made with (`nil` when it is not known).
    func port(ofMountAt mountPoint: String) async -> UInt16?
    /// Whether the process `pid` runs and `port` accepts connections: a live server of ours.
    func serverIsAlive(pid: Int32, port: UInt16) async -> Bool
    /// Whether `path` itself is the root of a loopback NFS volume, asked of the file system and not of the mount table (which spells a
    /// path the way the kernel does: a link in the path makes the two differ). `false` when it cannot tell.
    func isLoopbackMountPoint(_ path: String) async -> Bool
}

extension DriveMountRunner {
    public func isLoopbackMountPoint(_ path: String) async -> Bool { false }
}

public enum DriveFolderState: Equatable, Sendable {
    case missing
    case emptyFolder
    /// A file, a link, a folder with something in it, or a mount point.
    case occupied
}

/// The folders drives are mounted on. Calls are quick and synchronous, so that a mount point is picked and reserved in one step.
public protocol DriveFolders: Sendable {
    func state(of path: String) -> DriveFolderState
    /// Makes the folder and the ones above it.
    func create(_ path: String) throws
    /// `rmdir`: only an empty folder goes, never anything mounted on it. `true` when nothing is there afterwards.
    func removeIfEmpty(_ path: String) -> Bool
    /// Whether this user can make a folder in `base` (or, when it is missing, in the closest folder above it that exists).
    func canCreateFolders(in base: String) -> Bool
    /// Makes an empty file, as far as that works.
    func createEmptyFile(at path: String)
    /// The place `path` really is: every link resolved in the part that exists, the rest as written. The mount table holds paths
    /// this way, so a mount point has to be chosen this way too.
    func canonicalPath(_ path: String) -> String
}

extension DriveFolders {
    public func canonicalPath(_ path: String) -> String { path }
}

// MARK: Real implementations

/// Runs a command, and gives up on it: the process is ended after `timeout` and the caller gets its answer even when the process is stuck
/// in the kernel (a `mount_nfs` can be).
enum DriveProcess {
    struct Result: Sendable {
        var status: Int32
        var output: String
        var timedOut: Bool
    }

    /// The answer, given once: when the process has ended and its output has been read to the end, or (a child that it started can hold
    /// the pipe open for long) a second after it ended, or when it has not ended at the deadline and cannot be killed.
    private final class Run: Sendable {
        private struct State {
            var output = Data()
            var timedOut = false
            var exitStatus: Int32?
            var endOfOutput = false
            var continuation: CheckedContinuation<Result, Never>?
            var result: Result?
        }

        private let state = Mutex(State())

        func append(_ data: Data) {
            state.withLock { $0.output.append(data) }
        }

        func markTimedOut() {
            state.withLock { $0.timedOut = true }
        }

        func processEnded(status: Int32) {
            state.withLock { $0.exitStatus = status }
            settle(requireOutput: true)
        }

        func outputEnded() {
            state.withLock { $0.endOfOutput = true }
            settle(requireOutput: true)
        }

        /// What was read so far is the output.
        func giveUp(status: Int32) {
            settle(requireOutput: false, fallbackStatus: status)
        }

        func wait() async -> Result {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Result? in
                    if let result = state.result { return result }
                    state.continuation = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        }

        private func settle(requireOutput: Bool, fallbackStatus: Int32? = nil) {
            let pending = state.withLock { state -> (CheckedContinuation<Result, Never>, Result)? in
                guard state.result == nil else { return nil }
                if requireOutput, !(state.exitStatus != nil && state.endOfOutput) { return nil }
                guard let status = state.exitStatus ?? fallbackStatus else { return nil }
                let result = Result(status: status, output: String(decoding: state.output, as: UTF8.self), timedOut: state.timedOut)
                state.result = result
                guard let continuation = state.continuation else { return nil }
                state.continuation = nil
                return (continuation, result)
            }
            if let pending { pending.0.resume(returning: pending.1) }
        }
    }

    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> Result {
        let run = Run()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let queue = DispatchQueue.global()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                run.outputEnded()
            } else {
                run.append(data)
            }
        }
        process.terminationHandler = { process in
            run.processEnded(status: process.terminationStatus)
            queue.asyncAfter(deadline: .now() + 1) { run.giveUp(status: process.terminationStatus) }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return Result(status: 127, output: error.localizedDescription, timedOut: false)
        }
        let pid = process.processIdentifier
        queue.asyncAfter(deadline: .now() + timeout) {
            guard process.isRunning else { return }
            run.markTimedOut()
            process.terminate()
            queue.asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(pid, SIGKILL) }
                // a process that does not die (stuck in the kernel) must not hold up the caller
                queue.asyncAfter(deadline: .now() + 1) { run.giveUp(status: 124) }
            }
        }
        return await run.wait()
    }
}

/// `mount_nfs`, `umount` and `diskutil`, as a normal user (no `sudo`). The arguments of the mount are `NFSMount.arguments`.
public struct SystemDriveMountRunner: DriveMountRunner {
    public var mountTimeout: TimeInterval
    public var unmountTimeout: TimeInterval

    public init(mountTimeout: TimeInterval = 45, unmountTimeout: TimeInterval = 30) {
        self.mountTimeout = mountTimeout
        self.unmountTimeout = unmountTimeout
    }

    public func mount(port: UInt16, at mountPoint: String, options: NFSMount.Options) async throws {
        let result = await DriveProcess.run(NFSMount.mountExecutable, NFSMount.arguments(port: port, mountPoint: mountPoint, options: options),
                                            timeout: mountTimeout)
        if result.timedOut { throw DriveMountError.timedOut("mount_nfs") }
        guard result.status == 0 else {
            let message = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DriveMountError.mountFailed(message.isEmpty ? "mount_nfs failed (\(result.status))" : message)
        }
    }

    public func unmount(_ mountPoint: String, method: DriveUnmountMethod) async {
        switch method {
        case .plain: _ = await DriveProcess.run("/sbin/umount", [mountPoint], timeout: unmountTimeout)
        case .force: _ = await DriveProcess.run("/sbin/umount", ["-f", mountPoint], timeout: unmountTimeout)
        case .diskutil: _ = await DriveProcess.run("/usr/sbin/diskutil", ["unmount", "force", mountPoint], timeout: unmountTimeout)
        }
    }

    /// From `getfsstat` without waiting for any server, which is what `mount` prints (`mount` itself can hang on a dead hard mount).
    public func loopbackMounts() async -> [DriveVolume] {
        NFSMount.loopbackMounts().map { DriveVolume(mountPoint: $0.mountPoint) }
    }

    public func port(ofMountAt mountPoint: String) async -> UInt16? {
        await NFSMount.port(ofMountAt: mountPoint)
    }

    public func serverIsAlive(pid: Int32, port: UInt16) async -> Bool {
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        return NFSMount.isListening(port: port)
    }

    /// An NFS volume of a drive server (`NFSMount.isOurSource`) whose root is `path`: it is on another device than the folder around it. Done off the
    /// cooperative threads, because a call on a volume whose server is gone can block.
    public func isLoopbackMountPoint(_ path: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var volume = statfs()
                guard statfs(path, &volume) == 0 else { return continuation.resume(returning: false) }
                let type = withUnsafePointer(to: &volume.f_fstypename) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
                }
                let source = withUnsafePointer(to: &volume.f_mntfromname) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
                }
                guard NFSMount.isOurVolume(fileSystemType: type, source: source) else { return continuation.resume(returning: false) }
                var inside = stat(), outside = stat()
                guard stat(path, &inside) == 0, stat(path + "/..", &outside) == 0 else { return continuation.resume(returning: false) }
                continuation.resume(returning: inside.st_dev != outside.st_dev)
            }
        }
    }
}

public struct SystemDriveFolders: DriveFolders {
    public init() {}

    public func state(of path: String) -> DriveFolderState {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return .occupied }
        var volume = statfs()
        if statfs(path, &volume) == 0 {
            let mountedOn = withUnsafePointer(to: &volume.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { String(cString: $0) }
            }
            if mountedOn == path { return .occupied }
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return .occupied }
        return names.isEmpty ? .emptyFolder : .occupied
    }

    public func create(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    public func removeIfEmpty(_ path: String) -> Bool {
        if rmdir(path) == 0 { return true }
        return errno == ENOENT
    }

    public func canCreateFolders(in base: String) -> Bool {
        var folder = base
        while folder.count > 1, !FileManager.default.fileExists(atPath: folder) {
            folder = (folder as NSString).deletingLastPathComponent
        }
        return access(folder, W_OK | X_OK) == 0
    }

    public func createEmptyFile(at path: String) {
        let descriptor = open(path, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        if descriptor >= 0 { close(descriptor) }
    }

    public func canonicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        var existing = path
        var rest: [String] = []
        while true {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            if realpath(existing, &buffer) != nil {
                let resolved = String(cString: buffer)
                return rest.reversed().reduce(resolved) { $0 == "/" ? "/" + $1 : $0 + "/" + $1 }
            }
            guard existing.count > 1 else { return path }
            rest.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
    }
}
