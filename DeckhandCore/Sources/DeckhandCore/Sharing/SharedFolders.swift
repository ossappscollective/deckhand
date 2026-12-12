import Foundation
import UniformTypeIdentifiers

public enum SharedFolderError: LocalizedError, Equatable, Sendable {
    case notFound(String)
    case notAllowed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let path): "\(path) is not in the folders Deckhand shares"
        case .notAllowed(let path): "\(path) is outside the folders Deckhand shares"
        }
    }
}

/// The Mac folders a device may read, each under a name of its own: `/` lists them, `/Name/sub/file` is a file in one. Nothing
/// outside them can be named (`..` and links that lead out are refused), and nothing can be changed.
public struct SharedFolders: Sendable {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var isDirectory: Bool
        public var size: Int
        /// Milliseconds since 1970.
        public var modified: Int
        public var type: String

        public var json: JSONValue {
            .object(["name": .string(name), "dir": .bool(isDirectory), "size": .int(size), "modified": .int(modified),
                     "type": .string(type)])
        }
    }

    private struct Root: Sendable {
        let name: String
        let url: URL
    }

    private let roots: [Root]

    /// A folder with the name of another is told apart with a number (`Downloads`, `Downloads 2`). Folders that are gone are left out.
    public init(folders: [URL]) {
        var taken: Set<String> = []
        var roots: [Root] = []
        for folder in folders {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            let base = folder.lastPathComponent.isEmpty || folder.lastPathComponent == "/" ? "Mac" : folder.lastPathComponent
            var name = base
            var number = 2
            while taken.contains(name.lowercased()) {
                name = "\(base) \(number)"
                number += 1
            }
            taken.insert(name.lowercased())
            roots.append(Root(name: name, url: folder.resolvingSymlinksInPath()))
        }
        self.roots = roots
    }

    public var isEmpty: Bool { roots.isEmpty }

    /// What is in `path`, folders first.
    public func list(_ path: String) throws -> [Entry] {
        let parts = try components(of: path)
        if parts.isEmpty { return roots.map { Entry(name: $0.name, isDirectory: true, size: 0, modified: 0, type: Self.directoryType) } }
        let url = try resolve(parts)
        let contents = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Self.keys, options: [.skipsHiddenFiles])
        return contents.compactMap { try? entry(at: $0) }
            .sorted { ($0.isDirectory ? 0 : 1, $0.name.lowercased()) < ($1.isDirectory ? 0 : 1, $1.name.lowercased()) }
    }

    public func stat(_ path: String) throws -> Entry {
        let parts = try components(of: path)
        guard let first = parts.first else { return Entry(name: "", isDirectory: true, size: 0, modified: 0, type: Self.directoryType) }
        if parts.count == 1, let root = roots.first(where: { $0.name == first }) {
            return Entry(name: root.name, isDirectory: true, size: 0, modified: 0, type: Self.directoryType)
        }
        return try entry(at: try resolve(parts))
    }

    /// The file to read for `path`.
    public func file(_ path: String) throws -> URL {
        let url = try resolve(try components(of: path))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw SharedFolderError.notFound(path)
        }
        return url
    }

    // MARK: Paths

    static let directoryType = "vnd.android.document/directory"
    private static let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]

    private func components(of path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.contains(where: { $0 == ".." || $0 == "." || $0.contains("\0") }) else { throw SharedFolderError.notAllowed(path) }
        return parts
    }

    private func resolve(_ parts: [String]) throws -> URL {
        guard let first = parts.first, let root = roots.first(where: { $0.name == first }) else {
            throw SharedFolderError.notFound("/" + parts.joined(separator: "/"))
        }
        var url = root.url
        for part in parts.dropFirst() { url.appendPathComponent(part) }
        // a link inside the folder that leads outside it does not count
        let real = url.resolvingSymlinksInPath().path
        guard real == root.url.path || real.hasPrefix(root.url.path + "/") else {
            throw SharedFolderError.notAllowed("/" + parts.joined(separator: "/"))
        }
        return url.resolvingSymlinksInPath()
    }

    private func entry(at url: URL) throws -> Entry {
        let values = try url.resourceValues(forKeys: Set(Self.keys))
        let isDirectory = values.isDirectory ?? false
        return Entry(name: url.lastPathComponent, isDirectory: isDirectory, size: isDirectory ? 0 : (values.fileSize ?? 0),
                     modified: Int((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000),
                     type: isDirectory ? Self.directoryType : Self.mimeType(for: url))
    }

    static func mimeType(for url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }
}
