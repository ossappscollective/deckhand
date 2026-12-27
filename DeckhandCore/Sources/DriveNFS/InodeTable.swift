import DriveKit
import Foundation

/// One item the export has handed a file handle for. A node is its place in the tree (parent and name), so a rename is a
/// change of those two and every handle below keeps working.
final class Node {
    typealias Kind = RemoteFileAttributes.Kind

    let id: UInt64
    var parent: UInt64
    var name: String
    var kind: Kind
    /// Lives only in memory (a file macOS writes that must not reach the device, see `MacJunk`).
    var isOverlay: Bool
    var attributes: RemoteFileAttributes?
    var attributesExpiry: ContinuousClock.Instant = .now
    /// The children the export knows by name (never the whole directory: that is a listing).
    var children: [String: UInt64] = [:]
    /// Names that were not on the device when asked, until the time.
    var absent: [String: ContinuousClock.Instant] = [:]
    var lastUsed: UInt64 = 0
    /// Made here and not on the device yet.
    var isLocalNew = false
    /// Renamed to `.nfs.*` by a client that still has it open: it keeps its handle and its data until the client removes it.
    var isSilly = false
    /// Cannot be removed or replaced (the virtual `.metadata_never_index`).
    var isPinned = false
    /// Held in memory because a file with pending writes or a local file must not be forgotten.
    var isHeld = false
    /// When this server last uploaded the file: a client that did not get its COMMIT answered in time sends its last buffers again.
    var uploadedAt: ContinuousClock.Instant?
    var overlayData = Data()
    var createVerifier: UInt64?
    /// The table's `generation` when the node was made or last moved: a listing of the device taken before it does not know it.
    var changedAt: UInt64 = 0

    init(id: UInt64, parent: UInt64, name: String, kind: Kind, isOverlay: Bool) {
        self.id = id
        self.parent = parent
        self.name = name
        self.kind = kind
        self.isOverlay = isOverlay
    }
}

/// File ids and their tree. Bounded: past `maxNodes` the least recently used nodes nobody depends on are forgotten, and a
/// handle to one of them is stale.
final class InodeTable {
    static let rootID: UInt64 = 2

    private(set) var nodes: [UInt64: Node] = [:]
    private var nextID: UInt64 = 3
    private var tick: UInt64 = 0
    let maxNodes: Int
    /// Counts the changes of the tree (a node made, moved or removed).
    private(set) var generation: UInt64 = 0
    /// The nodes that only live in memory (`Node.isOverlay`).
    private(set) var overlayCount = 0
    /// Where `evictIfNeeded` gave up: it tries again only once the table has grown past it (a table full of nodes nobody may forget
    /// is not sorted again at every call).
    private var evictionBackoff = 0

    init(maxNodes: Int) {
        self.maxNodes = max(16, maxNodes)
        let root = Node(id: Self.rootID, parent: Self.rootID, name: "", kind: .directory, isOverlay: false)
        nodes[Self.rootID] = root
    }

    var root: Node { nodes[Self.rootID]! }
    var count: Int { nodes.count }

    func node(_ id: UInt64) -> Node? {
        guard let node = nodes[id] else { return nil }
        touch(node)
        return node
    }

    func touch(_ node: Node) {
        tick &+= 1
        node.lastUsed = tick
    }

    func parent(of node: Node) -> Node {
        nodes[node.parent] ?? root
    }

    @discardableResult
    func addChild(of directory: Node, name: String, kind: Node.Kind, isOverlay: Bool) -> Node {
        let node = Node(id: nextID, parent: directory.id, name: name, kind: kind, isOverlay: isOverlay)
        nextID += 1
        generation &+= 1
        node.changedAt = generation
        if isOverlay { overlayCount += 1 }
        nodes[node.id] = node
        directory.children[name] = node.id
        directory.absent[name] = nil
        touch(node)
        return node
    }

    /// Removes `node` and everything below it. Returns the removed nodes.
    @discardableResult
    func remove(_ node: Node) -> [Node] {
        guard node.id != Self.rootID else { return [] }
        generation &+= 1
        var removed: [Node] = []
        var stack = [node]
        while let current = stack.popLast() {
            removed.append(current)
            if nodes[current.id] != nil, current.isOverlay { overlayCount -= 1 }
            nodes[current.id] = nil
            for child in current.children.values {
                if let child = nodes[child] { stack.append(child) }
            }
            current.children = [:]
        }
        if let parent = nodes[node.parent], parent.children[node.name] == node.id {
            parent.children[node.name] = nil
        }
        return removed
    }

    /// `node` becomes `name` in `directory`.
    func move(_ node: Node, to directory: Node, name: String) {
        if let old = nodes[node.parent], old.children[node.name] == node.id {
            old.children[node.name] = nil
        }
        node.parent = directory.id
        node.name = name
        generation &+= 1
        node.changedAt = generation
        directory.children[name] = node.id
        directory.absent[name] = nil
    }

    /// Whether `node` is `ancestor` or lies below it.
    func isInside(_ node: Node, of ancestor: Node) -> Bool {
        var current = node
        var steps = 0
        while steps < 4096 {
            if current.id == ancestor.id { return true }
            if current.id == Self.rootID { return false }
            guard let next = nodes[current.parent] else { return false }
            current = next
            steps += 1
        }
        return false
    }

    /// The names from the root down to `node`.
    func components(of node: Node) -> [String] {
        var names: [String] = []
        var current = node
        var steps = 0
        while current.id != Self.rootID, steps < 4096 {
            names.append(current.name)
            guard let next = nodes[current.parent] else { break }
            current = next
            steps += 1
        }
        return names.reversed()
    }

    /// Forgets the least recently used leaves once the table is above its limit (down to nine tenths of it).
    func evictIfNeeded() {
        guard nodes.count > maxNodes else {
            evictionBackoff = 0
            return
        }
        guard nodes.count >= evictionBackoff else { return }
        let target = maxNodes - maxNodes / 10
        let candidates = nodes.values
            .filter { $0.id != Self.rootID && !$0.isOverlay && !$0.isHeld && !$0.isSilly && !$0.isLocalNew && $0.children.isEmpty }
            .sorted { $0.lastUsed < $1.lastUsed }
        for node in candidates {
            if nodes.count <= target { break }
            remove(node)
        }
        evictionBackoff = nodes.count > maxNodes ? nodes.count + max(16, maxNodes / 20) : 0
    }

    /// The in-memory files and folders to forget once there are `limit` of them: the least recently used (never a pinned node, nor a
    /// folder that has children), enough to go down to nine tenths of the limit. Empty while there is room.
    func overlayVictims(limit: Int, keeping: Node) -> [Node] {
        guard overlayCount >= limit else { return [] }
        let excess = overlayCount - (limit - max(1, limit / 10))
        return Array(
            nodes.values.filter { $0.isOverlay && !$0.isPinned && $0.children.isEmpty && $0.id != keeping.id }
                .sorted { $0.lastUsed < $1.lastUsed }.prefix(excess))
    }
}
