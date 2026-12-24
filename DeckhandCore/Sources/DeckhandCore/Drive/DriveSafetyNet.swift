import Darwin
import Foundation
import Synchronization

/// A mount point the app made, as written to `drives.json` before the mount and removed after the unmount.
public struct DriveRegistryEntry: Codable, Equatable, Sendable {
    public var serial: String
    public var mountPoint: String
    /// The port of the server that serves it.
    public var port: UInt16
    /// The Deckhand process that runs that server.
    public var pid: Int32
    /// The folder did not exist before the drive: it goes when the drive does.
    public var createdFolder: Bool
    public var started: Date

    public init(serial: String, mountPoint: String, port: UInt16, pid: Int32, createdFolder: Bool, started: Date = Date()) {
        self.serial = serial
        self.mountPoint = mountPoint
        self.port = port
        self.pid = pid
        self.createdFolder = createdFolder
        self.started = started
    }
}

public protocol DriveRegistryStore: Sendable {
    func load() -> [DriveRegistryEntry]
    func save(_ entries: [DriveRegistryEntry]) throws
    /// Reads the registry as it is now, applies `change` and writes it, as one step: the file is shared with every Deckhand that runs
    /// (a second instance, a development build), so nothing is kept from an earlier read. Returns what was written.
    @discardableResult
    func update(_ change: ([DriveRegistryEntry]) -> [DriveRegistryEntry]) throws -> [DriveRegistryEntry]
}

extension DriveRegistryStore {
    @discardableResult
    public func update(_ change: ([DriveRegistryEntry]) -> [DriveRegistryEntry]) throws -> [DriveRegistryEntry] {
        let list = change(load())
        try save(list)
        return list
    }
}

/// `~/Library/Application Support/Deckhand/drives.json`.
public struct FileDriveRegistryStore: DriveRegistryStore {
    private struct File: Codable {
        var version = 1
        var drives: [DriveRegistryEntry]
    }

    public static let defaultPath = NSHomeDirectory() + "/Library/Application Support/Deckhand/drives.json"
    public let path: String

    public init(path: String = FileDriveRegistryStore.defaultPath) {
        self.path = path
    }

    /// A file that is missing or cannot be read is an empty registry.
    public func load() -> [DriveRegistryEntry] {
        guard let data = FileManager.default.contents(atPath: path), let file = try? JSONDecoder.registry.decode(File.self, from: data) else {
            return []
        }
        return file.drives
    }

    /// Under an exclusive lock on a file next to the registry, so that two processes do not write over each other's change.
    public func update(_ change: ([DriveRegistryEntry]) -> [DriveRegistryEntry]) throws -> [DriveRegistryEntry] {
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let descriptor = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        if descriptor >= 0 {
            flock(descriptor, LOCK_EX)
        }
        defer {
            if descriptor >= 0 {
                flock(descriptor, LOCK_UN)
                close(descriptor)
            }
        }
        let list = change(load())
        try save(list)
        return list
    }

    public func save(_ entries: [DriveRegistryEntry]) throws {
        if entries.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder.registry.encode(File(drives: entries))
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

private extension JSONEncoder {
    static var registry: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var registry: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: Watchdog

public struct DriveWatchedMount: Equatable, Sendable {
    public var mountPoint: String
    /// Remove the folder after the unmount (when it is empty).
    public var removeFolder: Bool

    public init(mountPoint: String, removeFolder: Bool) {
        self.mountPoint = mountPoint
        self.removeFolder = removeFolder
    }
}

/// Unmounts what the app mounted when the app dies without doing it (a crash, `kill -9`): a mount whose server is gone is the one that
/// can take the whole Mac down.
public protocol DriveWatchdog: Sendable {
    /// Watches `mounts` for as long as process `parentPID` runs, in place of what was watched before. An empty list ends it.
    func watch(_ mounts: [DriveWatchedMount], parentPID: Int32) async
    /// The app is quitting cleanly: nothing is mounted any more.
    func stop() async
}

/// The text of the shell loop that the watchdog runs. A mount point comes from a device name, so every one is single quoted.
public enum DriveWatchdogScript {
    /// `'...'` with a `'` inside written as `'\\''`: nothing in it is special to the shell. A NUL cannot be in an argument at all, so it goes.
    public static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `kill`, a builtin of the shell, only looks whether the app still runs. Relative paths are left out: they mean nothing to a process
    /// that runs after the app is gone.
    public static func make(parentPID: Int32, mounts: [DriveWatchedMount], umount: String = "/sbin/umount", rmdir: String = "/bin/rmdir",
                            sleep: String = "/bin/sleep", interval: Int = 1) -> String {
        var script = "while kill -0 \(parentPID) 2>/dev/null; do \(quote(sleep)) \(max(1, interval)); done"
        for mount in mounts where mount.mountPoint.hasPrefix("/") {
            script += "; \(quote(umount)) -f \(quote(mount.mountPoint)) >/dev/null 2>&1"
            if mount.removeFolder { script += "; \(quote(rmdir)) \(quote(mount.mountPoint)) >/dev/null 2>&1" }
        }
        return script
    }
}

/// The real watchdog: a `/bin/sh` that outlives the app (a child that the app does not wait for, left to `launchd` when the app dies).
/// A new one is started before the old one is ended, so there is no moment without one.
public actor ShellDriveWatchdog: DriveWatchdog {
    private var process: Process?
    private var watching: (mounts: [DriveWatchedMount], pid: Int32)?
    private let executable: String
    private let umount: String

    public init(executable: String = "/bin/sh", umount: String = "/sbin/umount") {
        self.executable = executable
        self.umount = umount
    }

    public var isRunning: Bool { process?.isRunning ?? false }

    public func watch(_ mounts: [DriveWatchedMount], parentPID: Int32) async {
        if mounts.isEmpty { return end() }
        if let watching, watching.mounts == mounts, watching.pid == parentPID, process?.isRunning == true { return }
        let next = Process()
        next.executableURL = URL(fileURLWithPath: executable)
        next.arguments = ["-c", DriveWatchdogScript.make(parentPID: parentPID, mounts: mounts, umount: umount)]
        next.standardInput = FileHandle.nullDevice
        next.standardOutput = FileHandle.nullDevice
        next.standardError = FileHandle.nullDevice
        do {
            try next.run()
        } catch {
            return
        }
        let previous = process
        process = next
        watching = (mounts, parentPID)
        if let previous, previous.isRunning { previous.terminate() }
    }

    public func stop() async { end() }

    private func end() {
        if let process, process.isRunning { process.terminate() }
        process = nil
        watching = nil
    }
}

// MARK: Safety net

/// The registry and the watchdog together: what makes a mount recoverable. A mount point is `arm`ed before it is mounted and `disarm`ed
/// once it is unmounted for sure.
public actor DriveSafetyNet {
    private let store: any DriveRegistryStore
    private let watchdog: any DriveWatchdog
    private let pid: Int32
    /// What this run armed, kept here as well as in the file: the watchdog watches these, whatever another Deckhand did to the file.
    private var ours: [DriveRegistryEntry] = []

    public init(store: any DriveRegistryStore = FileDriveRegistryStore(), watchdog: any DriveWatchdog = ShellDriveWatchdog(),
                pid: Int32 = getpid()) {
        self.store = store
        self.watchdog = watchdog
        self.pid = pid
    }

    public var processID: Int32 { pid }

    /// The entries that this run did not make.
    func inheritedEntries() -> [DriveRegistryEntry] {
        current().filter { entry in !ours.contains(where: { DriveMountPoints.same($0.mountPoint, entry.mountPoint) }) }
    }

    /// Writes the mount point down and starts watching it. Throws when it cannot be written: a mount that cannot be found again is not made.
    public func arm(serial: String, mountPoint: String, port: UInt16, createdFolder: Bool) async throws {
        let entry = DriveRegistryEntry(serial: serial, mountPoint: mountPoint, port: port, pid: pid, createdFolder: createdFolder)
        do {
            try store.update { list in
                var list = list
                list.removeAll { DriveMountPoints.same($0.mountPoint, mountPoint) }
                list.append(entry)
                return list
            }
        } catch {
            throw DriveMountError.registryUnavailable(error.localizedDescription)
        }
        ours.removeAll { DriveMountPoints.same($0.mountPoint, mountPoint) }
        ours.append(entry)
        await updateWatchdog()
    }

    /// Forgets a mount point that is unmounted for sure.
    public func disarm(mountPoint: String) async {
        _ = try? store.update { list in
            var list = list
            list.removeAll { DriveMountPoints.same($0.mountPoint, mountPoint) }
            return list
        }
        ours.removeAll { DriveMountPoints.same($0.mountPoint, mountPoint) }
        await updateWatchdog()
    }

    /// Ends the watchdog for a clean quit (it is already ended when nothing is armed).
    public func shutdown() async {
        await watchdog.stop()
    }

    /// Read from the file each time: another Deckhand may have written to it since.
    private func current() -> [DriveRegistryEntry] { store.load() }

    private func updateWatchdog() async {
        await watchdog.watch(ours.map { DriveWatchedMount(mountPoint: $0.mountPoint, removeFolder: $0.createdFolder) }, parentPID: pid)
    }
}
