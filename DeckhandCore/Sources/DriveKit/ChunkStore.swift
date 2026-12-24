import Foundation

/// Which piece of which version of a file: a file that changed (new size or time) has other keys, so what was cached before
/// is never served for it.
struct ChunkKey: Hashable, Sendable {
    var path: String
    var index: Int
    var size: UInt64
    /// Milliseconds since 1970.
    var modified: Int64

    init(path: String, index: Int, attributes: RemoteFileAttributes) {
        self.path = path
        self.index = index
        size = attributes.size
        modified = Int64((attributes.modified.timeIntervalSince1970 * 1000).rounded())
    }
}

/// Pieces of files, the least recently used one going first when the bytes kept pass the budget.
struct ChunkStore {
    private final class Node {
        let key: ChunkKey
        let data: Data
        var newer: Node?
        weak var older: Node?
        init(key: ChunkKey, data: Data) {
            self.key = key
            self.data = data
        }
    }

    // `newer` is the strong link, `older` the weak one, so the chain has no cycle; the dictionary holds every node anyway.
    private var nodes: [ChunkKey: Node] = [:]
    private weak var newest: Node?
    private weak var oldest: Node?
    private(set) var byteCount = 0
    let budget: Int

    init(budget: Int) { self.budget = budget }

    var count: Int { nodes.count }

    func contains(_ key: ChunkKey) -> Bool { nodes[key] != nil }

    /// The piece, which becomes the most recently used.
    mutating func get(_ key: ChunkKey) -> Data? {
        guard let node = nodes[key] else { return nil }
        unlink(node)
        pushNewest(node)
        return node.data
    }

    mutating func insert(_ key: ChunkKey, _ data: Data) {
        guard data.count <= budget else { return }
        if let old = nodes[key] { remove(old) }
        let node = Node(key: key, data: data)
        nodes[key] = node
        pushNewest(node)
        byteCount += data.count
        while byteCount > budget, let victim = oldest, victim !== node { remove(victim) }
    }

    mutating func removeAll(where shouldRemove: (ChunkKey) -> Bool) {
        for key in Array(nodes.keys) where shouldRemove(key) {
            if let node = nodes[key] { remove(node) }
        }
    }

    mutating func removeAll() {
        nodes = [:]
        newest = nil
        oldest = nil
        byteCount = 0
    }

    private mutating func remove(_ node: Node) {
        unlink(node)
        nodes[node.key] = nil
        byteCount -= node.data.count
    }

    /// Takes a node out of the chain.
    private mutating func unlink(_ node: Node) {
        let newer = node.newer
        let older = node.older
        if newest === node { newest = older }
        if oldest === node { oldest = newer }
        newer?.older = older
        older?.newer = newer
        node.newer = nil
        node.older = nil
    }

    private mutating func pushNewest(_ node: Node) {
        node.older = newest
        node.newer = nil
        newest?.newer = node
        newest = node
        if oldest == nil { oldest = node }
    }
}
