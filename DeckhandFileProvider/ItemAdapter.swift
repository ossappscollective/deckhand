import FileProvider
import UniformTypeIdentifiers

/// What kind of item the system asks to create, in the numbers of `DHCreate.kind`.
enum CreatedKind {
    /// A file (0), a folder (1) or a link (2). `nil` when the type cannot be made on the device: an alias file is a Mac-only
    /// record of another item, and making it a file would leave an empty file with the alias's name.
    static func of(_ type: UTType?) -> Int? {
        guard let type else { return 0 }
        if type.conforms(to: .aliasFile) { return nil }
        if type.conforms(to: .symbolicLink) { return 2 }
        // `.directory` covers folders and packages (.rtfd, .xcodeproj, .app, iWork documents), which are folders on the device
        if type.conforms(to: .directory) { return 1 }
        return 0
    }
}

/// The identifiers the app uses for the three containers the system names itself.
enum ItemIdentifiers {
    static let root = "root"
    static let workingSet = "working-set"
    static let trash = "trash"

    /// The identifier the app knows for one of the system.
    static func app(_ identifier: NSFileProviderItemIdentifier) -> String {
        switch identifier {
        case .rootContainer: root
        case .workingSet: workingSet
        case .trashContainer: trash
        default: identifier.rawValue
        }
    }

    static func system(_ identifier: String) -> NSFileProviderItemIdentifier {
        switch identifier {
        case root: .rootContainer
        case workingSet: .workingSet
        case trash: .trashContainer
        default: NSFileProviderItemIdentifier(rawValue: identifier)
        }
    }
}

/// An item of the device, as the system wants it described.
final class ItemAdapter: NSObject, NSFileProviderItem {
    private let item: DHItem

    init(_ item: DHItem) {
        self.item = item
    }

    var itemIdentifier: NSFileProviderItemIdentifier { ItemIdentifiers.system(item.identifier) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { ItemIdentifiers.system(item.parentIdentifier) }
    var filename: String { item.filename }

    var contentType: UTType {
        switch item.kind {
        case 1: .folder
        case 2: .symbolicLink
        default: UTType(filenameExtension: (item.filename as NSString).pathExtension) ?? .data
        }
    }

    var capabilities: NSFileProviderItemCapabilities { NSFileProviderItemCapabilities(rawValue: UInt(item.capabilities)) }
    var documentSize: NSNumber? { item.kind == 0 ? NSNumber(value: item.size) : nil }
    var creationDate: Date? { Date(timeIntervalSince1970: item.modified) }
    var contentModificationDate: Date? { Date(timeIntervalSince1970: item.modified) }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: item.contentVersion, metadataVersion: item.metadataVersion)
    }
    var symlinkTargetPath: String? { item.symlinkTarget }

    var fileSystemFlags: NSFileProviderFileSystemFlags {
        var flags: NSFileProviderFileSystemFlags = [.userReadable]
        if item.capabilities & Int(NSFileProviderItemCapabilities.allowsWriting.rawValue) != 0 { flags.insert(.userWritable) }
        if item.kind == 1 || item.permissions & 0o100 != 0 { flags.insert(.userExecutable) }
        if item.isHidden { flags.insert(.hidden) }
        return flags
    }
}
