import Foundation

/// Turns device paths into the identifiers the system knows items by, and back.
///
/// The device gives no inode, so an item is named by its path: `p:/storage/emulated/0/DCIM/a.jpg`. The system wants an item to keep its
/// identifier when it is renamed or moved, so a move is remembered: the identifiers that named paths below the old place now resolve to
/// the new place (`moves`), and an item that is created afterwards at the old place gets an identifier of its own (`minted`).
/// This is kept in memory only. After the app restarts, an item that was moved is seen as a deletion and a creation, which the
/// system copes with (and the changes anchor changes then, so it looks at everything again).
struct ItemIdentity: Sendable {
    let rootPath: String
    private var pathOfMinted: [String: String] = [:]
    private var idOfMinted: [String: String] = [:]
    private var moves: [(from: String, to: String)] = []
    private var counter = 0
    private let maximumMoves = 2_000

    init(rootPath: String) {
        self.rootPath = ProviderPath.normalize(rootPath)
    }

    /// The device path of an identifier, or `nil` when it does not name an item below the root.
    func path(for identifier: String) -> String? {
        if identifier == ProviderID.root { return rootPath }
        if let path = pathOfMinted[identifier] { return path }
        guard identifier.hasPrefix(ProviderID.pathPrefix), !identifier.contains(ProviderID.separator) else { return nil }
        var path = String(identifier.dropFirst(ProviderID.pathPrefix.count))
        guard path.hasPrefix("/"), path == ProviderPath.normalize(path) else { return nil }
        for move in moves {
            if let moved = ProviderPath.replacingPrefix(path, from: move.from, to: move.to) { path = moved }
        }
        guard ProviderPath.contains(rootPath, path), path != rootPath else { return nil }
        return path
    }

    /// The identifier of the item at `path`.
    mutating func identifier(for path: String) -> String {
        if path == rootPath { return ProviderID.root }
        if let id = idOfMinted[path] { return id }
        var original = path
        for move in moves.reversed() {
            if let back = ProviderPath.replacingPrefix(original, from: move.to, to: move.from) { original = back }
        }
        let candidate = ProviderID.pathPrefix + original
        if self.path(for: candidate) == path { return candidate }
        counter += 1
        let id = "\(ProviderID.pathPrefix)\(path)\(ProviderID.separator)\(counter)"
        pathOfMinted[id] = path
        idOfMinted[path] = id
        return id
    }

    /// The item at `from` is now at `to` (and what was below it is below `to`): it keeps its identifier.
    mutating func recordMove(from: String, to: String) {
        forget(under: to)
        for (path, id) in idOfMinted {
            guard let moved = ProviderPath.replacingPrefix(path, from: from, to: to) else { continue }
            idOfMinted[path] = nil
            idOfMinted[moved] = id
            pathOfMinted[id] = moved
        }
        moves.append((from, to))
        if moves.count > maximumMoves { moves.removeFirst(maximumMoves / 4) }
    }

    /// The item at `path`, and what is below it, is gone.
    mutating func forget(under path: String) {
        for (itemPath, id) in idOfMinted where ProviderPath.replacingPrefix(itemPath, from: path, to: "") != nil {
            idOfMinted[itemPath] = nil
            pathOfMinted[id] = nil
        }
    }
}
