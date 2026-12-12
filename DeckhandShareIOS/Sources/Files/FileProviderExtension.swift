import FileProvider
import UniformTypeIdentifiers

/// The Mac's shared folders in the Files app and in every app's document picker, under "Deckhand". Read-only. An item is
/// named by its path in the shared folders (`/Downloads/photo.png`, `/` for the top); what is listed and the bytes of a file
/// come from Deckhand over `Link`.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {}

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        DispatchQueue.global().async {
            do {
                completionHandler(try Item.stat(identifier), nil)
            } catch {
                completionHandler(nil, Item.fileProviderError(error))
            }
            progress.completedUnitCount = 1
        }
        return progress
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let manager = NSFileProviderManager(for: domain)
        DispatchQueue.global().async {
            do {
                let item = try Item.stat(itemIdentifier)
                let directory = try manager?.temporaryDirectoryURL() ?? FileManager.default.temporaryDirectory
                let target = directory.appendingPathComponent(UUID().uuidString + "-" + item.filename)
                FileManager.default.createFile(atPath: target.path, contents: nil)
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                let link = try Link()
                let reply = try link.request(["op": "read", "path": item.path])
                let size = reply["size"] as? Int ?? 0
                try link.read(exactly: size) { try handle.write(contentsOf: $0) }
                completionHandler(target, item, nil)
            } catch {
                completionHandler(nil, nil, Item.fileProviderError(error))
            }
            progress.completedUnitCount = 1
        }
        return progress
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet { return WorkingSetEnumerator() }
        if containerItemIdentifier == .trashContainer { throw NSFileProviderError(.noSuchItem) }
        return FolderEnumerator(containerItemIdentifier)
    }

    // The Mac's folders cannot be changed from the device.

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
        return Progress()
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
        return Progress()
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        completionHandler(NSFileProviderError(.cannotSynchronize))
        return Progress()
    }
}

/// What is in a folder, asked of Deckhand each time the Files app opens it.
private final class FolderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier

    init(_ container: NSFileProviderItemIdentifier) { self.container = container }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        DispatchQueue.global().async { [container] in
            do {
                let path = Item.path(of: container)
                let reply = try Link().request(["op": "list", "path": path])
                let entries = reply["entries"] as? [[String: Any]] ?? []
                observer.didEnumerate(entries.map { Item(parent: path, entry: $0) })
                observer.finishEnumerating(upTo: nil)
            } catch {
                observer.finishEnumeratingWithError(Item.fileProviderError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data("deckhand".utf8)))
    }
}

/// Nothing is kept on the device, so nothing changes behind the Files app's back.
private final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data("deckhand".utf8)))
    }
}

final class Item: NSObject, NSFileProviderItem {
    let path: String
    private let parentPath: String
    private let name: String
    private let isDirectory: Bool
    private let size: Int
    private let modified: Int
    private let mime: String

    init(parent: String, entry: [String: Any]) {
        name = entry["name"] as? String ?? ""
        parentPath = parent
        path = parent == "/" ? "/" + name : parent + "/" + name
        isDirectory = entry["dir"] as? Bool ?? false
        size = entry["size"] as? Int ?? 0
        modified = entry["modified"] as? Int ?? 0
        mime = entry["type"] as? String ?? "application/octet-stream"
    }

    /// The top of the shared folders.
    private init(top: Void) {
        name = "Deckhand"
        parentPath = "/"
        path = "/"
        isDirectory = true
        size = 0
        modified = 0
        mime = ""
    }

    static func path(of identifier: NSFileProviderItemIdentifier) -> String { identifier == .rootContainer ? "/" : identifier.rawValue }

    static func identifier(of path: String) -> NSFileProviderItemIdentifier { path == "/" ? .rootContainer : NSFileProviderItemIdentifier(path) }

    static func stat(_ identifier: NSFileProviderItemIdentifier) throws -> Item {
        let path = path(of: identifier)
        if path == "/" { return Item(top: ()) }
        let entry = try Link().request(["op": "stat", "path": path])["entry"] as? [String: Any] ?? [:]
        let parent = (path as NSString).deletingLastPathComponent
        return Item(parent: parent.isEmpty ? "/" : parent, entry: entry)
    }

    /// Deckhand not running is what is wrong most of the time; the Files app says "server unreachable" for it.
    static func fileProviderError(_ error: Error) -> Error {
        if error is LinkError { return NSFileProviderError(.serverUnreachable) }
        return error
    }

    var itemIdentifier: NSFileProviderItemIdentifier { Item.identifier(of: path) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { Item.identifier(of: parentPath) }
    var filename: String { name }
    var contentType: UTType { isDirectory ? .folder : (UTType(mimeType: mime) ?? UTType(filenameExtension: (name as NSString).pathExtension) ?? .data) }
    var capabilities: NSFileProviderItemCapabilities { isDirectory ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading] }
    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: size) }
    var contentModificationDate: Date? { modified > 0 ? Date(timeIntervalSince1970: TimeInterval(modified) / 1000) : nil }
    var itemVersion: NSFileProviderItemVersion {
        let version = Data("\(size)-\(modified)".utf8)
        return NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
    }
}
