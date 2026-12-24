import DriveKit
import Foundation

/// What a folder held the last time it was listed: the base the next listing is compared with, and the pages Finder scrolls through
/// (so the device is asked once per visit, not once per page).
struct FolderSnapshot: Sendable {
    struct Entry: Equatable, Sendable {
        var attributes: RemoteFileAttributes
        var linkTarget: String?
    }

    var entries: [String: Entry]
    var fetched: ContinuousClock.Instant
    var touched: ContinuousClock.Instant
    private var orderCache: [String]?

    init(entries: [String: Entry], at instant: ContinuousClock.Instant) {
        self.entries = entries
        fetched = instant
        touched = instant
    }

    /// The order every page of a folder comes in: by name without regard to case, then by exact name.
    static func sortKey(_ name: String) -> String { name.lowercased() + "\u{0}" + name }

    /// The names in page order.
    mutating func sortedNames() -> [String] {
        if let orderCache { return orderCache }
        let order = entries.keys.map { (key: Self.sortKey($0), name: $0) }.sorted { $0.key < $1.key }.map(\.name)
        orderCache = order
        return order
    }

    mutating func replace(entries: [String: Entry], at instant: ContinuousClock.Instant) {
        self.entries = entries
        fetched = instant
        orderCache = nil
    }

    mutating func set(_ name: String, _ entry: Entry?) {
        entries[name] = entry
        orderCache = nil
    }

    /// What differs between this folder as it was and `newer`: names created, names changed and names deleted.
    func difference(to newer: [String: Entry]) -> (created: [String], changed: [String], deleted: [String]) {
        var created: [String] = []
        var changed: [String] = []
        for (name, entry) in newer {
            if let old = entries[name] {
                if old != entry { changed.append(name) }
            } else {
                created.append(name)
            }
        }
        let deleted = entries.keys.filter { newer[$0] == nil }
        return (created.sorted(), changed.sorted(), deleted.sorted())
    }
}

/// The changes the system has not seen yet. A change is the identifier of an item that was created, changed or deleted; what the item
/// looks like now is read from the snapshots when the system asks, so a thing that changed ten times is reported once.
struct ChangeLog: Sendable {
    struct Record: Sendable {
        enum Operation: Sendable { case upsert(path: String), delete }
        var sequence: UInt64
        var identifier: String
        var parent: String
        var operation: Operation
    }

    private(set) var records: [Record] = []
    /// The sequence of the last change, `0` before the first.
    private(set) var last: UInt64 = 0
    /// Changes up to here were dropped to bound the memory: an anchor older than this cannot be served.
    private(set) var dropped: UInt64 = 0
    let limit: Int

    init(limit: Int) { self.limit = limit }

    mutating func append(identifier: String, parent: String, operation: Record.Operation) {
        last += 1
        records.append(Record(sequence: last, identifier: identifier, parent: parent, operation: operation))
        if records.count > limit {
            let excess = records.count - limit + limit / 10
            dropped = records[min(excess, records.count) - 1].sequence
            records.removeFirst(min(excess, records.count))
        }
    }

    /// The records after `sequence`, in order.
    func records(after sequence: UInt64) -> ArraySlice<Record> {
        guard let first = records.firstIndex(where: { $0.sequence > sequence }) else { return [] }
        return records[first...]
    }
}
