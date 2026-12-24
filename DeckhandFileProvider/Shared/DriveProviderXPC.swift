import Foundation
import Security

// The language the Finder extension and Deckhand speak to each other. This file is compiled into both targets (the app and
// DeckhandFileProvider), so it holds the protocols, the value classes they carry, and nothing that belongs to only one side.
//
// Who talks to whom:
//   * Deckhand (not sandboxed) runs an anonymous NSXPCListener and serves `DriveServing`: every question Finder asks the extension
//     ends up here, and the answer comes from the device.
//   * The extension (sandboxed) is started by the system and cannot find Deckhand by itself. So Deckhand asks the system for the
//     extension's service (`NSFileProviderManager.getService`), connects to it, and hands it its listener's endpoint
//     (`DriveExtensionControl.setEndpoint`). The extension then connects back to that endpoint and talks `DriveServing`.
//   * Progress goes the other way on that same connection (`DriveExtensionControl.reportProgress`).
// Every class is named with `@objc(DH...)`, so the archive does not carry the name of the module, which differs between the two.

nonisolated enum DriveXPC {
    static let appBundleIdentifier = "com.ossappscollective.Deckhand"
    static let extensionBundleIdentifier = "com.ossappscollective.Deckhand.FileProvider"
    /// The File Provider service the extension offers on the root of each domain.
    static let controlServiceName = "com.ossappscollective.Deckhand.fileprovider.control"
    /// Posted (Darwin notification) by an extension that has no connection to Deckhand, so that Deckhand hands out its endpoint again.
    static let endpointWantedNotification = "com.ossappscollective.Deckhand.fileprovider.endpoint-wanted"
    /// Bumped when the protocols change incompatibly; the extension and the app of one build always agree, a stale extension does not.
    static let protocolVersion = 1
    /// The `userInfo` key of a name collision that holds the identifier of the item in the way (the extension turns it into the error the
    /// system wants, which carries the item).
    static let collidingItemKey = "DHCollidingItem"

    /// The code signing requirement the other side has to meet: its identifier, and our own team when we have one (the app and the
    /// extension of a build are signed by the same team; an ad hoc build has none).
    static func peerRequirement(for identifier: String) -> String {
        var requirement = "identifier \"\(identifier)\""
        if let team = ownTeamIdentifier() {
            requirement += " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        return requirement
    }

    static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    static func servingInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: DriveServing.self)
        func allow(_ classes: [AnyClass], _ selector: Selector, argument: Int, reply: Bool) {
            interface.setClasses(NSSet(array: classes) as! Set<AnyHashable>, for: selector, argumentIndex: argument, ofReply: reply)
        }
        allow([DHItem.self], #selector(DriveServing.item(domain:identifier:reply:)), argument: 0, reply: true)
        allow([DHPage.self], #selector(DriveServing.folderContent(domain:identifier:page:pageSize:reply:)), argument: 0, reply: true)
        allow([DHChanges.self], #selector(DriveServing.changes(domain:container:anchor:reply:)), argument: 0, reply: true)
        allow([DHVersion.self], #selector(DriveServing.fetchContents(domain:identifier:version:strict:destination:token:reply:)),
              argument: 2, reply: false)
        allow([DHItem.self], #selector(DriveServing.fetchContents(domain:identifier:version:strict:destination:token:reply:)),
              argument: 0, reply: true)
        allow([DHVersion.self],
              #selector(DriveServing.fetchPartialContents(domain:identifier:version:strict:location:length:alignment:destination:token:reply:)),
              argument: 2, reply: false)
        allow([DHFetchedRange.self],
              #selector(DriveServing.fetchPartialContents(domain:identifier:version:strict:location:length:alignment:destination:token:reply:)),
              argument: 0, reply: true)
        allow([DHCreate.self], #selector(DriveServing.createItem(domain:template:contents:token:reply:)), argument: 1, reply: false)
        allow([DHItem.self], #selector(DriveServing.createItem(domain:template:contents:token:reply:)), argument: 0, reply: true)
        allow([DHModify.self], #selector(DriveServing.modifyItem(domain:change:contents:token:reply:)), argument: 1, reply: false)
        allow([DHModifyResult.self], #selector(DriveServing.modifyItem(domain:change:contents:token:reply:)), argument: 0, reply: true)
        allow([DHVersion.self], #selector(DriveServing.deleteItem(domain:identifier:baseVersion:recursive:reply:)), argument: 2, reply: false)
        allow([NSArray.self, NSString.self], #selector(DriveServing.materializedFolders(domain:identifiers:)), argument: 1, reply: false)
        return interface
    }

    static func controlInterface() -> NSXPCInterface {
        NSXPCInterface(with: DriveExtensionControl.self)
    }
}

// MARK: Protocols

/// What the extension asks Deckhand. `domain` is the File Provider domain identifier of the device; item identifiers are the ones
/// the app made (the extension maps the system's root, working set and trash to `root`, `working-set` and `trash`).
/// `destination` and `contents` are open files, passed as file descriptors: the extension is sandboxed and Deckhand is not, and a
/// descriptor works across that (a path into the extension's container would not, without the user being asked).
/// `token` names a request, so that it can be cancelled (`cancel`) and its progress told (`reportProgress`).
@objc(DHDriveServing) nonisolated protocol DriveServing {
    func hello(reply: @escaping @Sendable (Int) -> Void)
    func item(domain: String, identifier: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void)
    /// `page` is `nil` for the first page.
    func folderContent(domain: String, identifier: String, page: Data?, pageSize: Int, reply: @escaping @Sendable (DHPage?, NSError?) -> Void)
    /// A folder is open in Finder (or no longer), so changes in it are looked for. `watcher` names whoever has it open (an enumerator),
    /// so that saying it twice counts once.
    func watch(domain: String, identifier: String, watcher: String, watching: Bool)
    /// The folders that the system holds on disk (its materialized set), all of them each time. The system does not list such a folder
    /// again when it is opened, so a change on the device reaches it only through the working set, and the app looks at these folders
    /// for changes (a few at a time, after the ones that are open).
    func materializedFolders(domain: String, identifiers: [String])
    func currentAnchor(domain: String, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func changes(domain: String, container: String, anchor: Data?, reply: @escaping @Sendable (DHChanges?, NSError?) -> Void)
    func fetchContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, destination: FileHandle, token: String,
                       reply: @escaping @Sendable (DHItem?, NSError?) -> Void)
    func fetchPartialContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, location: Int64, length: Int64,
                              alignment: Int64, destination: FileHandle, token: String, reply: @escaping @Sendable (DHFetchedRange?, NSError?) -> Void)
    func fetchThumbnail(domain: String, identifier: String, maxPixel: Int, reply: @escaping @Sendable (Data?, NSError?) -> Void)
    func createItem(domain: String, template: DHCreate, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void)
    func modifyItem(domain: String, change: DHModify, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHModifyResult?, NSError?) -> Void)
    func deleteItem(domain: String, identifier: String, baseVersion: DHVersion?, recursive: Bool, reply: @escaping @Sendable (NSError?) -> Void)
    func cancel(token: String)
}

/// What Deckhand tells the extension.
@objc(DHDriveExtensionControl) nonisolated protocol DriveExtensionControl {
    /// Where the extension finds `DriveServing`.
    func setEndpoint(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable () -> Void)
    func reportProgress(token: String, completed: Int64, total: Int64)
}

// MARK: Values

/// An item. `kind` is 0 for a file, 1 for a folder and 2 for a link; `capabilities` are the bits of `NSFileProviderItemCapabilities`.
@objc(DHItem) nonisolated final class DHItem: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let identifier: String
    let parentIdentifier: String
    let filename: String
    let kind: Int
    let size: Int64
    let modified: Double
    let permissions: Int
    let contentVersion: Data
    let metadataVersion: Data
    let symlinkTarget: String?
    let capabilities: Int
    let isHidden: Bool

    init(identifier: String, parentIdentifier: String, filename: String, kind: Int, size: Int64, modified: Double, permissions: Int,
         contentVersion: Data, metadataVersion: Data, symlinkTarget: String?, capabilities: Int, isHidden: Bool) {
        self.identifier = identifier
        self.parentIdentifier = parentIdentifier
        self.filename = filename
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.symlinkTarget = symlinkTarget
        self.capabilities = capabilities
        self.isHidden = isHidden
    }

    func encode(with coder: NSCoder) {
        coder.encode(identifier as NSString, forKey: "id")
        coder.encode(parentIdentifier as NSString, forKey: "parent")
        coder.encode(filename as NSString, forKey: "name")
        coder.encode(kind, forKey: "kind")
        coder.encode(size, forKey: "size")
        coder.encode(modified, forKey: "modified")
        coder.encode(permissions, forKey: "permissions")
        coder.encode(contentVersion as NSData, forKey: "contentVersion")
        coder.encode(metadataVersion as NSData, forKey: "metadataVersion")
        coder.encode(symlinkTarget as NSString?, forKey: "target")
        coder.encode(capabilities, forKey: "capabilities")
        coder.encode(isHidden, forKey: "hidden")
    }

    required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(of: NSString.self, forKey: "id") as String?,
              let parent = coder.decodeObject(of: NSString.self, forKey: "parent") as String?,
              let name = coder.decodeObject(of: NSString.self, forKey: "name") as String?,
              let contentVersion = coder.decodeObject(of: NSData.self, forKey: "contentVersion") as Data?,
              let metadataVersion = coder.decodeObject(of: NSData.self, forKey: "metadataVersion") as Data? else { return nil }
        self.identifier = identifier
        parentIdentifier = parent
        filename = name
        kind = coder.decodeInteger(forKey: "kind")
        size = coder.decodeInt64(forKey: "size")
        modified = coder.decodeDouble(forKey: "modified")
        permissions = coder.decodeInteger(forKey: "permissions")
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        symlinkTarget = coder.decodeObject(of: NSString.self, forKey: "target") as String?
        capabilities = coder.decodeInteger(forKey: "capabilities")
        isHidden = coder.decodeBool(forKey: "hidden")
    }
}

/// The version of an item as the system holds it.
@objc(DHVersion) nonisolated final class DHVersion: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let content: Data
    let metadata: Data

    init(content: Data, metadata: Data) {
        self.content = content
        self.metadata = metadata
    }

    func encode(with coder: NSCoder) {
        coder.encode(content as NSData, forKey: "content")
        coder.encode(metadata as NSData, forKey: "metadata")
    }

    required init?(coder: NSCoder) {
        guard let content = coder.decodeObject(of: NSData.self, forKey: "content") as Data?,
              let metadata = coder.decodeObject(of: NSData.self, forKey: "metadata") as Data? else { return nil }
        self.content = content
        self.metadata = metadata
    }
}

@objc(DHPage) nonisolated final class DHPage: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let items: [DHItem]
    let nextPage: Data?

    init(items: [DHItem], nextPage: Data?) {
        self.items = items
        self.nextPage = nextPage
    }

    func encode(with coder: NSCoder) {
        coder.encode(items as NSArray, forKey: "items")
        coder.encode(nextPage as NSData?, forKey: "next")
    }

    required init?(coder: NSCoder) {
        guard let items = coder.decodeObject(of: [NSArray.self, DHItem.self], forKey: "items") as? [DHItem] else { return nil }
        self.items = items
        nextPage = coder.decodeObject(of: NSData.self, forKey: "next") as Data?
    }
}

@objc(DHChanges) nonisolated final class DHChanges: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let updated: [DHItem]
    let deleted: [String]
    let anchor: Data
    let moreComing: Bool

    init(updated: [DHItem], deleted: [String], anchor: Data, moreComing: Bool) {
        self.updated = updated
        self.deleted = deleted
        self.anchor = anchor
        self.moreComing = moreComing
    }

    func encode(with coder: NSCoder) {
        coder.encode(updated as NSArray, forKey: "updated")
        coder.encode(deleted as NSArray, forKey: "deleted")
        coder.encode(anchor as NSData, forKey: "anchor")
        coder.encode(moreComing, forKey: "more")
    }

    required init?(coder: NSCoder) {
        guard let updated = coder.decodeObject(of: [NSArray.self, DHItem.self], forKey: "updated") as? [DHItem],
              let deleted = coder.decodeObject(of: [NSArray.self, NSString.self], forKey: "deleted") as? [String],
              let anchor = coder.decodeObject(of: NSData.self, forKey: "anchor") as Data? else { return nil }
        self.updated = updated
        self.deleted = deleted
        self.anchor = anchor
        moreComing = coder.decodeBool(forKey: "more")
    }
}

/// What a partial fetch wrote: the range of the file that is in the destination, at its own offsets.
@objc(DHFetchedRange) nonisolated final class DHFetchedRange: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let item: DHItem
    let location: Int64
    let length: Int64
    let isWholeFile: Bool

    init(item: DHItem, location: Int64, length: Int64, isWholeFile: Bool) {
        self.item = item
        self.location = location
        self.length = length
        self.isWholeFile = isWholeFile
    }

    func encode(with coder: NSCoder) {
        coder.encode(item, forKey: "item")
        coder.encode(location, forKey: "location")
        coder.encode(length, forKey: "length")
        coder.encode(isWholeFile, forKey: "whole")
    }

    required init?(coder: NSCoder) {
        guard let item = coder.decodeObject(of: DHItem.self, forKey: "item") else { return nil }
        self.item = item
        location = coder.decodeInt64(forKey: "location")
        length = coder.decodeInt64(forKey: "length")
        isWholeFile = coder.decodeBool(forKey: "whole")
    }
}

/// An item the system wants to create. `modified` is `nil` when the system gave no date.
@objc(DHCreate) nonisolated final class DHCreate: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let parentIdentifier: String
    let filename: String
    let kind: Int
    let modified: NSNumber?
    let permissions: NSNumber?
    let mayAlreadyExist: Bool

    init(parentIdentifier: String, filename: String, kind: Int, modified: Double?, permissions: Int?, mayAlreadyExist: Bool) {
        self.parentIdentifier = parentIdentifier
        self.filename = filename
        self.kind = kind
        self.modified = modified.map { NSNumber(value: $0) }
        self.permissions = permissions.map { NSNumber(value: $0) }
        self.mayAlreadyExist = mayAlreadyExist
    }

    func encode(with coder: NSCoder) {
        coder.encode(parentIdentifier as NSString, forKey: "parent")
        coder.encode(filename as NSString, forKey: "name")
        coder.encode(kind, forKey: "kind")
        coder.encode(modified, forKey: "modified")
        coder.encode(permissions, forKey: "permissions")
        coder.encode(mayAlreadyExist, forKey: "exists")
    }

    required init?(coder: NSCoder) {
        guard let parent = coder.decodeObject(of: NSString.self, forKey: "parent") as String?,
              let name = coder.decodeObject(of: NSString.self, forKey: "name") as String? else { return nil }
        parentIdentifier = parent
        filename = name
        kind = coder.decodeInteger(forKey: "kind")
        modified = coder.decodeObject(of: NSNumber.self, forKey: "modified")
        permissions = coder.decodeObject(of: NSNumber.self, forKey: "permissions")
        mayAlreadyExist = coder.decodeBool(forKey: "exists")
    }
}

/// A change to an item: what is `nil` is not changed. `contents` (the file argument of the call) carries new content.
@objc(DHModify) nonisolated final class DHModify: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let identifier: String
    let newName: String?
    let newParentIdentifier: String?
    let modified: NSNumber?
    let baseVersion: DHVersion?
    let failOnConflict: Bool

    init(identifier: String, newName: String?, newParentIdentifier: String?, modified: Double?, baseVersion: DHVersion?, failOnConflict: Bool) {
        self.identifier = identifier
        self.newName = newName
        self.newParentIdentifier = newParentIdentifier
        self.modified = modified.map { NSNumber(value: $0) }
        self.baseVersion = baseVersion
        self.failOnConflict = failOnConflict
    }

    func encode(with coder: NSCoder) {
        coder.encode(identifier as NSString, forKey: "id")
        coder.encode(newName as NSString?, forKey: "name")
        coder.encode(newParentIdentifier as NSString?, forKey: "parent")
        coder.encode(modified, forKey: "modified")
        coder.encode(baseVersion, forKey: "base")
        coder.encode(failOnConflict, forKey: "fail")
    }

    required init?(coder: NSCoder) {
        guard let identifier = coder.decodeObject(of: NSString.self, forKey: "id") as String? else { return nil }
        self.identifier = identifier
        newName = coder.decodeObject(of: NSString.self, forKey: "name") as String?
        newParentIdentifier = coder.decodeObject(of: NSString.self, forKey: "parent") as String?
        modified = coder.decodeObject(of: NSNumber.self, forKey: "modified")
        baseVersion = coder.decodeObject(of: DHVersion.self, forKey: "base")
        failOnConflict = coder.decodeBool(forKey: "fail")
    }
}

@objc(DHModifyResult) nonisolated final class DHModifyResult: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }

    let item: DHItem
    /// The content on the device is not what the system sent: it has to fetch it again.
    let fetchContent: Bool

    init(item: DHItem, fetchContent: Bool) {
        self.item = item
        self.fetchContent = fetchContent
    }

    func encode(with coder: NSCoder) {
        coder.encode(item, forKey: "item")
        coder.encode(fetchContent, forKey: "fetch")
    }

    required init?(coder: NSCoder) {
        guard let item = coder.decodeObject(of: DHItem.self, forKey: "item") else { return nil }
        self.item = item
        fetchContent = coder.decodeBool(forKey: "fetch")
    }
}
