import Foundation

/// What a mounted device looks like to the layers that put it on the Mac (the NFS drive and the File Provider): one
/// directory tree with POSIX-like semantics, whatever is behind it (adb's sync protocol for an Android device or an
/// emulator). Paths are absolute device paths (`/storage/emulated/0/DCIM/a.jpg`); a mount shows the tree below a root
/// path of its own, and the layers map between the two.
public protocol DeviceFileSystem: Sendable {
    /// Attributes of the item at `path`, or `nil` when there is none. A link is reported as a link (not followed).
    func attributes(at path: String) async throws -> RemoteFileAttributes?
    /// The items of a directory, with the attributes of each (one round trip: no per-item stat is needed afterwards).
    func list(_ path: String) async throws -> [RemoteEntry]
    /// Up to `length` bytes of a file from `offset`. Fewer (or none) comes back at the end of the file.
    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data
    /// The target of a symbolic link.
    func readLink(_ path: String) async throws -> String
    /// Copies a whole file to the Mac (`destination` is replaced).
    func download(_ path: String, to destination: URL) async throws
    /// Replaces (or creates) a file with the content of a file on the Mac, and gives it `permissions` and the modification time `modified`.
    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws
    func makeDirectory(_ path: String) async throws
    /// Removes a file, a link or an empty directory.
    func remove(_ path: String) async throws
    func move(_ path: String, to destination: String) async throws
    func setModified(_ path: String, to date: Date) async throws
    func setPermissions(_ path: String, to permissions: UInt16) async throws
    /// Total and free bytes of the storage that holds `path`.
    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage
}

public struct RemoteFileAttributes: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case file, directory, symlink, other }

    public var kind: Kind
    public var size: UInt64
    public var modified: Date
    /// The permission bits (`0o644`), without the file type.
    public var permissions: UInt16

    public init(kind: Kind, size: UInt64, modified: Date, permissions: UInt16) {
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }
}

public struct RemoteEntry: Equatable, Sendable {
    public var name: String
    public var attributes: RemoteFileAttributes

    public init(name: String, attributes: RemoteFileAttributes) {
        self.name = name
        self.attributes = attributes
    }
}

public struct RemoteVolumeUsage: Equatable, Sendable {
    public var totalBytes: UInt64
    public var freeBytes: UInt64

    public init(totalBytes: UInt64, freeBytes: UInt64) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
    }
}

public enum DeviceFileSystemError: LocalizedError, Equatable, Sendable {
    case notFound(String)
    case notADirectory(String)
    case isADirectory(String)
    case alreadyExists(String)
    case notEmpty(String)
    case permissionDenied(String)
    case noSpace
    /// The device went away (unplugged, adb restarted, emulator stopped).
    case deviceGone(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let path): "\(path) does not exist on the device"
        case .notADirectory(let path): "\(path) is not a folder"
        case .isADirectory(let path): "\(path) is a folder"
        case .alreadyExists(let path): "\(path) already exists on the device"
        case .notEmpty(let path): "\(path) is not empty"
        case .permissionDenied(let path): "The device does not allow access to \(path)"
        case .noSpace: "The device is out of space"
        case .deviceGone(let serial): "\(serial) is no longer connected"
        case .failed(let reason): reason
        }
    }
}
