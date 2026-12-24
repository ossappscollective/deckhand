import DriveKit
import Foundation

/// The identifiers the system knows items by. An item below the root is `p:` and its device path, so an identifier can be turned
/// back into a path without a database (see `ItemIdentity` for what happens when an item is moved).
public enum ProviderID {
    public static let root = "root"
    public static let workingSet = "working-set"
    public static let trash = "trash"
    static let pathPrefix = "p:"
    /// Separates the path from a counter in an identifier that had to be minted (a path is never allowed to contain it).
    static let separator = "\u{1F}"
}

/// What the system may do with an item. The raw values are the ones of `NSFileProviderItemCapabilities`, so the extension can pass them on.
public struct ProviderCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let reading = ProviderCapabilities(rawValue: 1 << 0)
    /// For a folder: adding items to it.
    public static let writing = ProviderCapabilities(rawValue: 1 << 1)
    public static let reparenting = ProviderCapabilities(rawValue: 1 << 2)
    public static let renaming = ProviderCapabilities(rawValue: 1 << 3)
    public static let deleting = ProviderCapabilities(rawValue: 1 << 5)

    public static let readOnly: ProviderCapabilities = [.reading]
    public static let all: ProviderCapabilities = [.reading, .writing, .reparenting, .renaming, .deleting]
}

/// Which content and which metadata of an item the system holds. Two versions are equal when size and modification time (content)
/// or permissions and modification time (metadata) are: the device offers nothing better.
public struct ProviderItemVersion: Hashable, Sendable {
    public var content: Data
    public var metadata: Data

    public init(content: Data, metadata: Data) {
        self.content = content
        self.metadata = metadata
    }

    public init(_ attributes: RemoteFileAttributes) {
        let seconds = Int64(attributes.modified.timeIntervalSince1970.rounded(.down))
        switch attributes.kind {
        case .directory: content = Data("d".utf8)
        default: content = Data("c\(attributes.size).\(seconds)".utf8)
        }
        metadata = Data("m\(attributes.permissions).\(seconds)".utf8)
    }
}

public struct ProviderItem: Hashable, Sendable {
    public enum Kind: Int, Sendable {
        case file = 0
        case folder = 1
        case symlink = 2
    }

    public var identifier: String
    public var parentIdentifier: String
    /// The path on the device.
    public var path: String
    public var name: String
    public var kind: Kind
    public var size: UInt64
    public var modified: Date
    public var permissions: UInt16
    public var version: ProviderItemVersion
    public var capabilities: ProviderCapabilities
    public var symlinkTarget: String?

    /// Names that start with a dot are hidden, as they are on the Mac.
    public var isHidden: Bool { name.hasPrefix(".") }
    public var isFolder: Bool { kind == .folder }
}

/// One page of a folder. `next` is `nil` after the last one.
public struct ProviderPage: Sendable {
    public var items: [ProviderItem]
    public var next: Data?

    public init(items: [ProviderItem], next: Data?) {
        self.items = items
        self.next = next
    }
}

/// A point in the list of changes. The system keeps it between runs, so it carries the run (`epoch`): one from before the app
/// started is out of date, and the system then looks at everything again.
public struct ProviderAnchor: Hashable, Sendable {
    public var epoch: UInt64
    public var sequence: UInt64

    public init(epoch: UInt64, sequence: UInt64) {
        self.epoch = epoch
        self.sequence = sequence
    }

    public init?(data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        func word(_ range: Range<Int>) -> UInt64 { bytes[range].reduce(0) { $0 << 8 | UInt64($1) } }
        epoch = word(0..<8)
        sequence = word(8..<16)
    }

    public var data: Data {
        var bytes: [UInt8] = []
        for value in [epoch, sequence] {
            for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
        }
        return Data(bytes)
    }
}

public struct ProviderChanges: Sendable {
    /// Items that were created or changed, parents before children.
    public var updated: [ProviderItem]
    public var deleted: [String]
    public var anchor: ProviderAnchor
    /// More changes follow: ask again from `anchor`.
    public var moreComing: Bool

    public init(updated: [ProviderItem], deleted: [String], anchor: ProviderAnchor, moreComing: Bool) {
        self.updated = updated
        self.deleted = deleted
        self.anchor = anchor
        self.moreComing = moreComing
    }
}

/// What a partial fetch put in the file: the bytes from `location` to `location + length` are in it at their own offsets.
public struct ProviderFetchedRange: Sendable {
    public var item: ProviderItem
    public var location: UInt64
    public var length: UInt64
    /// The range is the whole file.
    public var isWholeFile: Bool
}

public struct ProviderCreateRequest: Sendable {
    public var parentIdentifier: String
    public var name: String
    public var kind: ProviderItem.Kind
    /// The content of a file (a file on the Mac). A file without content is created empty.
    public var contents: URL?
    public var modified: Date?
    public var permissions: UInt16?
    /// The item may be there already (a folder that is merged into another): it is then reused.
    public var mayAlreadyExist: Bool

    public init(parentIdentifier: String, name: String, kind: ProviderItem.Kind, contents: URL? = nil, modified: Date? = nil,
                permissions: UInt16? = nil, mayAlreadyExist: Bool = false) {
        self.parentIdentifier = parentIdentifier
        self.name = name
        self.kind = kind
        self.contents = contents
        self.modified = modified
        self.permissions = permissions
        self.mayAlreadyExist = mayAlreadyExist
    }
}

public struct ProviderModifyRequest: Sendable {
    public var identifier: String
    /// The version of the item that the system last saw in sync (`nil` when there never was one).
    public var baseVersion: ProviderItemVersion?
    /// New content (a file on the Mac).
    public var contents: URL?
    public var newName: String?
    public var newParentIdentifier: String?
    public var modified: Date?
    public var failOnConflict: Bool

    public init(identifier: String, baseVersion: ProviderItemVersion? = nil, contents: URL? = nil, newName: String? = nil,
                newParentIdentifier: String? = nil, modified: Date? = nil, failOnConflict: Bool = false) {
        self.identifier = identifier
        self.baseVersion = baseVersion
        self.contents = contents
        self.newName = newName
        self.newParentIdentifier = newParentIdentifier
        self.modified = modified
        self.failOnConflict = failOnConflict
    }
}

public struct ProviderModifyResult: Sendable {
    public var item: ProviderItem
    /// The content on the device is not what the system sent: it must fetch it again (a conflict, kept as a copy).
    public var fetchContent: Bool
}

/// What can go wrong, in the terms the system understands (the host turns each into an error of the File Provider domain).
public enum ProviderError: LocalizedError, Equatable, Sendable {
    case noSuchItem(String)
    /// There is an item with that name already; `existing` is its identifier when it is known.
    case filenameCollision(existing: String?)
    case notAFolder(String)
    case isAFolder(String)
    case directoryNotEmpty(String)
    /// The device refuses the deletion (permission, or the item changed since the system last saw it).
    case deletionRejected(String)
    case permissionDenied(String)
    case readOnly
    case noSpace
    case syncAnchorExpired
    /// The device is gone or does not answer.
    case unreachable(String)
    /// The item on the device is not the version the system wanted to change (see `ProviderModifyRequest.failOnConflict`).
    case versionConflict
    case versionNoLongerAvailable
    case invalidName(String)
    case unsupported(String)
    case cancelled
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .noSuchItem(let path): "\(path) does not exist on the device"
        case .filenameCollision: "An item with this name exists already"
        case .notAFolder(let path): "\(path) is not a folder"
        case .isAFolder(let path): "\(path) is a folder"
        case .directoryNotEmpty(let path): "\(path) is not empty"
        case .deletionRejected(let path): "The device does not let \(path) be deleted"
        case .permissionDenied(let path): "The device does not allow access to \(path)"
        case .readOnly: "This device is mounted read only"
        case .noSpace: "The device is out of space"
        case .syncAnchorExpired: "The list of changes is out of date"
        case .unreachable(let reason): reason
        case .versionConflict: "The item changed on the device"
        case .versionNoLongerAvailable: "That version of the item is no longer on the device"
        case .invalidName(let name): "\"\(name)\" is not a name a device item can have"
        case .unsupported(let what): "\(what) is not supported"
        case .cancelled: "Cancelled"
        case .failed(let reason): reason
        }
    }

    /// The provider's error for what the device layer threw.
    static func from(_ error: Error) -> ProviderError {
        if let error = error as? ProviderError { return error }
        if error is CancellationError { return .cancelled }
        guard let error = error as? DeviceFileSystemError else { return .failed(error.localizedDescription) }
        switch error {
        case .notFound(let path): return .noSuchItem(path)
        case .notADirectory(let path): return .notAFolder(path)
        case .isADirectory(let path): return .isAFolder(path)
        case .alreadyExists: return .filenameCollision(existing: nil)
        case .notEmpty(let path): return .directoryNotEmpty(path)
        case .permissionDenied(let path): return .permissionDenied(path)
        case .noSpace: return .noSpace
        case .deviceGone: return .unreachable(error.localizedDescription)
        case .failed(let reason): return .failed(reason)
        }
    }
}
