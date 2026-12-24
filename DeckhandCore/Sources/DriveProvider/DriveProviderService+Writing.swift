import DriveKit
import Foundation

/// Changes made from the Mac: create, change, move and delete.
///
/// A change is written to the device, then the item is read back, so that what goes to the system is what the device now says
/// (the modification time of an upload is the device's, for one). The snapshot of the folder is patched at once: the next poll then
/// finds nothing to report for a change the system itself made.
extension DriveProviderService {
    private func requireWritable() throws {
        if configuration.readOnly { throw ProviderError.readOnly }
    }

    private func attributes(at path: String) async throws -> RemoteFileAttributes? {
        let attributes = try await device { try await fileSystem.attributes(at: path) }
        return attributes?.kind == .other ? nil : attributes
    }

    /// The item at `path` as the device has it now; the folder's snapshot is patched with it.
    private func readBack(_ path: String) async throws -> ProviderItem {
        let parent = ProviderPath.parent(of: path)
        let name = ProviderPath.name(of: path)
        guard let attributes = try await attributes(at: path) else { throw ProviderError.noSuchItem(path) }
        let target = try await linkTarget(path, attributes)
        noteWrite(in: parent)
        patch(folder: parent, name: name, attributes: attributes, linkTarget: target)
        return makeItem(parent: parent, name: name, entry: .init(attributes: attributes, linkTarget: target))
    }

    private func upload(_ source: URL?, to path: String, permissions: UInt16, modified: Date?) async throws {
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        var file = source
        if file == nil {
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("deckhand-empty-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: empty.path, contents: nil) else { throw ProviderError.failed("Cannot create a file") }
            temporary = empty
            file = empty
        }
        guard let file else { return }
        try await device { try await fileSystem.upload(from: file, to: path, permissions: permissions | 0o600, modified: modified) }
    }

    public func createItem(_ request: ProviderCreateRequest) async throws -> ProviderItem {
        try requireWritable()
        guard ProviderPath.isValidName(request.name) else { throw ProviderError.invalidName(request.name) }
        let parent = try path(for: request.parentIdentifier)
        guard let parentAttributes = try await attributes(at: parent) else { throw ProviderError.noSuchItem(parent) }
        guard parentAttributes.kind == .directory else { throw ProviderError.notAFolder(parent) }
        let path = ProviderPath.child(parent, request.name)
        noteWrite(in: parent)
        if let existing = try await attributes(at: path) {
            let identifier = identity.identifier(for: path)
            guard request.mayAlreadyExist else { throw ProviderError.filenameCollision(existing: identifier) }
            switch (request.kind, existing.kind) {
            case (.folder, .directory): return try await readBack(path)
            case (.file, .file): break
            default: throw ProviderError.filenameCollision(existing: identifier)
            }
        }
        switch request.kind {
        case .folder:
            try await device { try await fileSystem.makeDirectory(path) }
            if let modified = request.modified { try? await fileSystem.setModified(path, to: modified) }
        case .file:
            try await upload(request.contents, to: path, permissions: (request.permissions ?? 0o664) & 0o777, modified: request.modified)
        case .symlink:
            throw ProviderError.unsupported("Creating a link")
        }
        return try await readBack(path)
    }

    /// "photo.jpg" becomes "photo (Mac copy).jpg", and "photo (Mac copy 2).jpg" if that is taken.
    private func conflictCopyPath(of path: String) async throws -> String {
        let parent = ProviderPath.parent(of: path)
        let name = ProviderPath.name(of: path) as NSString
        let base = name.deletingPathExtension
        let ext = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        var number = 1
        while true {
            let label = number == 1 ? "Mac copy" : "Mac copy \(number)"
            let candidate = ProviderPath.child(parent, "\(base) (\(label))\(ext)")
            if try await attributes(at: candidate) == nil { return candidate }
            number += 1
        }
    }

    public func modifyItem(_ request: ProviderModifyRequest) async throws -> ProviderModifyResult {
        try requireWritable()
        let source = try path(for: request.identifier)
        guard source != identity.rootPath else { throw ProviderError.permissionDenied(source) }
        guard let attributes = try await attributes(at: source) else { throw ProviderError.noSuchItem(source) }
        let sourceParent = ProviderPath.parent(of: source)
        noteWrite(in: sourceParent)
        var fetchContent = false

        if let contents = request.contents {
            switch attributes.kind {
            case .directory: throw ProviderError.isAFolder(source)
            case .symlink, .other: throw ProviderError.unsupported("Changing the content of a link")
            case .file: break
            }
            let moved = request.baseVersion.map { $0.content != ProviderItemVersion(attributes).content } ?? false
            if moved && request.failOnConflict { throw ProviderError.versionConflict }
            if moved {
                // The file changed on the device since the system last saw it: the edit is kept as a copy next to it, and the
                // system fetches the device's version into the original, so neither is lost.
                let copy = try await conflictCopyPath(of: source)
                try await upload(contents, to: copy, permissions: attributes.permissions & 0o777, modified: request.modified)
                let copyItem = try await readBack(copy)
                log.append(identifier: copyItem.identifier, parent: copyItem.parentIdentifier, operation: .upsert(path: copy))
                changeHandler?()
                fetchContent = true
            } else {
                try await upload(contents, to: source, permissions: attributes.permissions & 0o777, modified: request.modified)
            }
        } else if let modified = request.modified, attributes.kind != .symlink,
                  abs(modified.timeIntervalSince(attributes.modified)) >= 1 {
            try await device { try await fileSystem.setModified(source, to: modified) }
        }

        var path = source
        let newName = request.newName ?? ProviderPath.name(of: source)
        guard ProviderPath.isValidName(newName) else { throw ProviderError.invalidName(newName) }
        var destinationParent = sourceParent
        if let identifier = request.newParentIdentifier { destinationParent = try self.path(for: identifier) }
        let destination = ProviderPath.child(destinationParent, newName)
        if destination != source {
            if attributes.kind == .directory && ProviderPath.contains(source, destination) {
                throw ProviderError.failed("A folder cannot be moved into itself")
            }
            if destinationParent != sourceParent {
                guard let parentAttributes = try await self.attributes(at: destinationParent) else { throw ProviderError.noSuchItem(destinationParent) }
                guard parentAttributes.kind == .directory else { throw ProviderError.notAFolder(destinationParent) }
            }
            // a rename that changes only the case finds the item itself at the destination (the device does not tell the cases apart);
            // the device's own move tells that from another item
            if destination.lowercased() != source.lowercased(), try await self.attributes(at: destination) != nil {
                throw ProviderError.filenameCollision(existing: identity.identifier(for: destination))
            }
            noteWrite(in: destinationParent)
            try await device { try await fileSystem.move(source, to: destination) }
            identity.recordMove(from: source, to: destination)
            moveSnapshots(from: source, to: destination)
            patch(folder: sourceParent, name: ProviderPath.name(of: source), attributes: nil)
            path = destination
        }
        let item = try await readBack(path)
        return ProviderModifyResult(item: item, fetchContent: fetchContent)
    }

    /// What was recorded about the folders below `source` is now about those below `destination`.
    private func moveSnapshots(from source: String, to destination: String) {
        for (key, snapshot) in snapshots {
            guard let moved = ProviderPath.replacingPrefix(key, from: source, to: destination) else { continue }
            snapshots[key] = nil
            snapshots[moved] = snapshot
        }
        for key in watches.keys where ProviderPath.replacingPrefix(key, from: source, to: "") != nil { watches[key] = nil }
        for (key, round) in materialized {
            guard let moved = ProviderPath.replacingPrefix(key, from: source, to: destination) else { continue }
            materialized[key] = nil
            materialized[moved] = round
        }
        for key in links.keys where ProviderPath.replacingPrefix(key, from: source, to: "") != nil { links[key] = nil }
    }

    /// Deletes an item. An item the device does not have is already deleted. A folder needs `recursive` to be deleted with what it holds.
    public func deleteItem(_ identifier: String, baseVersion: ProviderItemVersion? = nil, recursive: Bool = false) async throws {
        try requireWritable()
        // What the system names and the device does not have (an identifier from before a restart, a folder that is gone) is deleted already.
        guard let path = identity.path(for: identifier) else { return }
        guard path != identity.rootPath else { throw ProviderError.deletionRejected(path) }
        let parent = ProviderPath.parent(of: path)
        noteWrite(in: parent)
        guard let attributes = try await attributes(at: path) else {
            forget(path, in: parent)
            return
        }
        if let baseVersion, attributes.kind != .directory, baseVersion.content != ProviderItemVersion(attributes).content {
            throw ProviderError.deletionRejected(path)
        }
        do {
            if attributes.kind == .directory {
                if recursive {
                    try await requireNothingUnseen(below: path)
                    try await removeTree(path)
                } else {
                    guard try await device({ try await fileSystem.list(path) }).isEmpty else { throw ProviderError.directoryNotEmpty(path) }
                    try await device { try await fileSystem.remove(path) }
                }
            } else {
                try await device { try await fileSystem.remove(path) }
            }
        } catch ProviderError.permissionDenied {
            throw ProviderError.deletionRejected(path)
        }
        if recursive && attributes.kind == .directory { reportDeletions(below: path) }
        forget(path, in: parent)
    }

    /// The system deleted a folder with what it holds, and expects the provider to report the deletion of everything in it that it
    /// knows (what was listed). The folder itself is not reported: the call that deleted it says so.
    private func reportDeletions(below path: String) {
        let folders = snapshots.keys.filter { ProviderPath.replacingPrefix($0, from: path, to: "") != nil }.sorted()
        var reported = false
        for folder in folders {
            guard let snapshot = snapshots[folder] else { continue }
            let parent = identity.identifier(for: folder)
            for name in snapshot.entries.keys.sorted() {
                log.append(identifier: identity.identifier(for: ProviderPath.child(folder, name)), parent: parent, operation: .delete)
                reported = true
            }
        }
        if reported { changeHandler?() }
    }

    private func forget(_ path: String, in parent: String) {
        purge(path)
        identity.forget(under: path)
        patch(folder: parent, name: ProviderPath.name(of: path), attributes: nil)
    }

    /// A folder deleted with what it holds takes with it whatever the device has put in it since the system last heard: a recursive
    /// delete the system asks for is about the items it knows. When the folder holds something the system has not been told of (not
    /// in the snapshot, changed since, or recorded and not yet taken from the changes), nothing is deleted: the system takes the
    /// changes, and shows the item before it is asked again. Folders that were never listed are not compared (nothing was told of them).
    private func requireNothingUnseen(below path: String) async throws {
        let known = snapshots.keys.contains { ProviderPath.replacingPrefix($0, from: path, to: "") != nil }
        guard known else { return }
        for record in log.records(after: reportedSequence) {
            if case .upsert(let changed) = record.operation, changed != path, ProviderPath.replacingPrefix(changed, from: path, to: "") != nil {
                throw ProviderError.directoryNotEmpty(path)
            }
        }
        var folders = [path]
        while let folder = folders.popLast() {
            let live = try await device { try await fileSystem.list(folder) }
            let snapshot = snapshots[folder]
            for entry in live where ProviderPath.isValidName(entry.name) && entry.attributes.kind != .other {
                if let snapshot {
                    guard let seen = snapshot.entries[entry.name] else { throw ProviderError.directoryNotEmpty(path) }
                    if entry.attributes.kind != .directory, seen.attributes != entry.attributes { throw ProviderError.directoryNotEmpty(path) }
                }
                if entry.attributes.kind == .directory { folders.append(ProviderPath.child(folder, entry.name)) }
            }
        }
    }

    private func removeTree(_ path: String) async throws {
        for entry in try await device({ try await fileSystem.list(path) }) where ProviderPath.isValidName(entry.name) {
            let child = ProviderPath.child(path, entry.name)
            if entry.attributes.kind == .directory {
                try await removeTree(child)
            } else {
                try await device { try await fileSystem.remove(child) }
            }
        }
        try await device { try await fileSystem.remove(path) }
    }
}
