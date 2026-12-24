import Foundation

/// How long and how much `CachedDeviceFileSystem` remembers.
public struct CacheConfiguration: Sendable {
    /// How long the attributes of an item (or the fact that it does not exist) are believed.
    public var itemTTL: TimeInterval
    /// How long a folder's listing is believed before it is checked again.
    public var directoryTTL: TimeInterval
    /// When a listing is due, the folder itself is looked at first: unchanged (same modification time and size), the listing is
    /// believed for another `directoryTTL`, but never for longer than this in all. `0` always lists again.
    public var directoryMaxAge: TimeInterval
    /// How long the free space of a volume is believed.
    public var usageTTL: TimeInterval
    /// The size of the aligned pieces a file is read and cached in.
    public var chunkSize: Int
    /// The most bytes of file content kept.
    public var chunkBudget: Int
    /// How many chunks past the one being read are fetched ahead of a sequential reader (`0` for none).
    public var readAheadChunks: Int
    /// When the attributes of one item are due and its folder's listing is known, listing the folder again is cheaper than
    /// asking about every sibling, up to this many entries. Bigger folders are asked about one item at a time.
    public var siblingRefreshLimit: Int
    /// The most items remembered (a mount of a whole phone can see hundreds of thousands).
    public var maxItems: Int
    /// A monotonic clock in seconds; tests supply their own.
    public var clock: @Sendable () -> TimeInterval
    /// The wall clock, to tell a folder modified a moment ago (its modification time has whole seconds, so a change in the
    /// same second would not show) from one that settled; tests supply their own.
    public var wallClock: @Sendable () -> Date

    public init(itemTTL: TimeInterval = 3, directoryTTL: TimeInterval = 3, directoryMaxAge: TimeInterval = 15, usageTTL: TimeInterval = 5,
                chunkSize: Int = 1 << 20, chunkBudget: Int = 64 << 20, readAheadChunks: Int = 1, siblingRefreshLimit: Int = 2000,
                maxItems: Int = 200_000, clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.itemTTL = itemTTL
        self.directoryTTL = directoryTTL
        self.directoryMaxAge = directoryMaxAge
        self.usageTTL = usageTTL
        self.chunkSize = max(1, chunkSize)
        self.chunkBudget = max(0, chunkBudget)
        self.readAheadChunks = max(0, readAheadChunks)
        self.siblingRefreshLimit = siblingRefreshLimit
        self.maxItems = max(1, maxItems)
        self.clock = clock
        self.wallClock = wallClock
    }
}
