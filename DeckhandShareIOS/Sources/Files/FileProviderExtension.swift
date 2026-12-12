import FileProvider
import UniformTypeIdentifiers

/// The Mac's shared folders in the Files app and in every app's document picker, under "Deckhand". Read-only. An item is
/// named by its path in the shared folders (`/Downloads/photo.png`, `/` for the top); what is listed and the bytes of a file
/// come from Deckhand over `Link`.
///
/// This is the extension of the older kind (`NSFileProviderExtension`), not the replicated one: the simulator's fileproviderd
/// cannot make the items of a replicated extension ("cannotSetMetadata"), the Files app stays empty. Here it asks the
/// enumerators and shows what they say; a file is put in the extension's storage when someone opens it.
final class FileProviderExtension: NSFileProviderExtension {
    override func item(for identifier: NSFileProviderItemIdentifier) throws -> NSFileProviderItem {
        do { return try Item.stat(identifier) } catch { throw Item.fileProviderError(error) }
    }

    /// Where the file of an item is kept once opened: `<storage>/<the identifier, in base 64>/<its name>`.
    override func urlForItem(withPersistentIdentifier identifier: NSFileProviderItemIdentifier) -> URL? {
        let name = identifier == .rootContainer ? "Deckhand" : (identifier.rawValue as NSString).lastPathComponent
        return NSFileProviderManager.default.documentStorageURL
            .appendingPathComponent(Data(identifier.rawValue.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_"))
            .appendingPathComponent(name)
    }

    override func persistentIdentifierForItem(at url: URL) -> NSFileProviderItemIdentifier? {
        let encoded = url.deletingLastPathComponent().lastPathComponent.replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: encoded), let raw = String(data: data, encoding: .utf8) else { return nil }
        return NSFileProviderItemIdentifier(raw)
    }

    override func providePlaceholder(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        DispatchQueue.global().async {
            do {
                guard let identifier = self.persistentIdentifierForItem(at: url) else { throw NSFileProviderError(.noSuchItem) }
                let item = try Item.stat(identifier)
                let placeholder = NSFileProviderManager.placeholderURL(for: url)
                try FileManager.default.createDirectory(at: placeholder.deletingLastPathComponent(), withIntermediateDirectories: true)
                try NSFileProviderManager.writePlaceholder(at: placeholder, withMetadata: item)
                completionHandler(nil)
            } catch {
                completionHandler(Item.fileProviderError(error))
            }
        }
    }

    override func startProvidingItem(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        DispatchQueue.global().async {
            do {
                guard let identifier = self.persistentIdentifierForItem(at: url) else { throw NSFileProviderError(.noSuchItem) }
                let path = Item.path(of: identifier)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                let link = try Link()
                let reply = try link.request(["op": "read", "path": path])
                let size = reply["size"] as? Int ?? 0
                try link.read(exactly: size) { try handle.write(contentsOf: $0) }
                completionHandler(nil)
            } catch {
                try? FileManager.default.removeItem(at: url)
                completionHandler(Item.fileProviderError(error))
            }
        }
    }

    override func stopProvidingItem(at url: URL) {
        try? FileManager.default.removeItem(at: url)
        providePlaceholder(at: url) { _ in }
    }

    override func itemChanged(at url: URL) {}

    override func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .workingSet { return WorkingSetEnumerator() }
        return FolderEnumerator(containerItemIdentifier)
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

    private static let undated: TimeInterval = 1_000_000_000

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
    var typeIdentifier: String { contentType.identifier }
    var capabilities: NSFileProviderItemCapabilities { isDirectory ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading] }
    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: size) }
    /// A folder at the top has no date of its own, and the system refuses an item without one ("cannotSetMetadata").
    var contentModificationDate: Date? { Date(timeIntervalSince1970: modified > 0 ? TimeInterval(modified) / 1000 : Item.undated) }
    var creationDate: Date? { contentModificationDate }
    var itemVersion: NSFileProviderItemVersion {
        let version = Data("\(size)-\(modified)".utf8)
        return NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
    }
}
