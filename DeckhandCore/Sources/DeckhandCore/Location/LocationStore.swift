import CryptoKit
import Foundation

public enum LocationMode: String, Codable, CaseIterable, Sendable {
    /// One place, set when it is chosen.
    case point
    /// A way, played along.
    case route
}

/// How fast a route is played, as the choice of the person: the router's and a file's timing are `.recorded`.
public enum PaceChoice: String, Codable, CaseIterable, Sendable {
    case fixed, recorded
}

/// Where the route on the map comes from.
public enum RouteOrigin: Codable, Equatable, Sendable {
    /// Places chosen on the map, found a way between by the router.
    case drawn
    /// A GPX file of the history, played as it is.
    case file(id: String)
}

/// Everything about the Location tool that is kept for the next time Deckhand opens: the last place, the last route and
/// how it was played.
public struct LocationSession: Codable, Equatable, Sendable {
    public var mode = LocationMode.point
    public var pin: GeoPoint?
    public var waypoints: [GeoPoint] = []
    public var profile = RoutingProfile.auto
    public var origin = RouteOrigin.drawn
    public var routeName: String?
    /// The shape found for the waypoints, or the file's, and the time of each point.
    public var path: [GeoPoint]?
    public var times: [Double]?
    public var pace = PaceChoice.fixed
    public var fixedSpeed = 50.0
    public var speedFactor = 1.0
    public var repeatMode = RoutePlayer.Repeat.once
    public var noise = 0.0
    public var interval = 1.0
    public var altitude = 0.0
    public var mapStyle = "liberty"
    public var mapCenter: GeoPoint?
    public var mapZoom: Double?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case mode, pin, waypoints, profile, origin, routeName, path, times, pace, fixedSpeed, speedFactor, repeatMode, noise, interval,
             altitude, mapStyle, mapCenter, mapZoom
    }

    /// A session of an older version, or one with a field this version does not know, still opens.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? values.decode(LocationMode.self, forKey: .mode)) ?? mode
        pin = try? values.decode(GeoPoint.self, forKey: .pin)
        waypoints = (try? values.decode([GeoPoint].self, forKey: .waypoints)) ?? []
        profile = (try? values.decode(RoutingProfile.self, forKey: .profile)) ?? profile
        origin = (try? values.decode(RouteOrigin.self, forKey: .origin)) ?? origin
        routeName = try? values.decode(String.self, forKey: .routeName)
        path = try? values.decode([GeoPoint].self, forKey: .path)
        times = try? values.decode([Double].self, forKey: .times)
        pace = (try? values.decode(PaceChoice.self, forKey: .pace)) ?? pace
        fixedSpeed = (try? values.decode(Double.self, forKey: .fixedSpeed)) ?? fixedSpeed
        speedFactor = (try? values.decode(Double.self, forKey: .speedFactor)) ?? speedFactor
        repeatMode = (try? values.decode(RoutePlayer.Repeat.self, forKey: .repeatMode)) ?? repeatMode
        noise = (try? values.decode(Double.self, forKey: .noise)) ?? noise
        interval = (try? values.decode(Double.self, forKey: .interval)) ?? interval
        altitude = (try? values.decode(Double.self, forKey: .altitude)) ?? altitude
        mapStyle = (try? values.decode(String.self, forKey: .mapStyle)) ?? mapStyle
        mapCenter = try? values.decode(GeoPoint.self, forKey: .mapCenter)
        mapZoom = try? values.decode(Double.self, forKey: .mapZoom)
    }
}

/// A GPX file that was imported (or a route that was kept), as the history lists it.
public struct RouteHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case imported, saved }

    public var id: String
    public var name: String
    public var kind: Kind
    public var addedAt: Date
    /// Metres.
    public var distance: Double
    /// Seconds the file recorded, if it did.
    public var duration: Double?
    public var pointCount: Int
    public var start: GeoPoint
    /// Whether the file has a pace to replay (times or speeds).
    public var hasPace: Bool

    var fileName: String { id + ".gpx" }
}

/// Where the Location tool keeps what must outlive it: the last session, and the GPX files of the history. A few files in a
/// folder: nothing else indexes them.
public struct LocationStore: Sendable {
    public static let defaultDirectory = NSHomeDirectory() + "/Library/Application Support/Deckhand/Location"
    /// The history keeps this many routes; the oldest go first.
    public static let historyLimit = 100

    public let directory: String

    public init(directory: String = LocationStore.defaultDirectory) {
        self.directory = directory
    }

    private var sessionURL: URL { URL(fileURLWithPath: directory).appendingPathComponent("session.json") }
    private var indexURL: URL { URL(fileURLWithPath: directory).appendingPathComponent("history.json") }
    private func fileURL(of entry: RouteHistoryEntry) -> URL { URL(fileURLWithPath: directory).appendingPathComponent("routes/" + entry.fileName) }

    // MARK: Session

    public func loadSession() -> LocationSession {
        guard let data = try? Data(contentsOf: sessionURL), let session = try? JSONDecoder().decode(LocationSession.self, from: data) else {
            return LocationSession()
        }
        return session
    }

    public func save(_ session: LocationSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        write(data, to: sessionURL)
    }

    // MARK: History

    /// The newest first.
    public func history() -> [RouteHistoryEntry] {
        guard let data = try? Data(contentsOf: indexURL), let entries = try? JSONDecoder.dated.decode([RouteHistoryEntry].self, from: data) else {
            return []
        }
        return entries.sorted { $0.addedAt > $1.addedAt }
    }

    /// Keeps a GPX file. The same file imported again is not kept twice: it comes back to the top.
    @discardableResult
    public func add(gpx data: Data, name: String, kind: RouteHistoryEntry.Kind, now: Date = Date()) throws -> RouteHistoryEntry {
        let document = try GPX.parse(data)
        guard let track = document.primary else { throw GPXError.empty }
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(24)
        var entries = history()
        let path = track.path
        let entry = RouteHistoryEntry(id: String(id), name: name, kind: kind, addedAt: now, distance: path.length,
                                      duration: track.duration ?? (path.hasRecordedPace ? path.duration : nil),
                                      pointCount: track.points.count, start: track.points[0].point, hasPace: path.hasRecordedPace)
        entries.removeAll { $0.id == entry.id }
        entries.insert(entry, at: 0)
        for dropped in entries.dropFirst(Self.historyLimit) { try? FileManager.default.removeItem(at: fileURL(of: dropped)) }
        entries = Array(entries.prefix(Self.historyLimit))
        write(data, to: fileURL(of: entry))
        try writeIndex(entries)
        return entry
    }

    public func gpx(of entry: RouteHistoryEntry) -> Data? { try? Data(contentsOf: fileURL(of: entry)) }

    public func remove(_ entry: RouteHistoryEntry) {
        try? FileManager.default.removeItem(at: fileURL(of: entry))
        try? writeIndex(history().filter { $0.id != entry.id })
    }

    public func clearHistory() {
        for entry in history() { try? FileManager.default.removeItem(at: fileURL(of: entry)) }
        try? writeIndex([])
    }

    public func rename(_ entry: RouteHistoryEntry, to name: String) {
        var entries = history()
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].name = name
        try? writeIndex(entries)
    }

    // MARK: Files

    private func writeIndex(_ entries: [RouteHistoryEntry]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        write(try encoder.encode(entries), to: indexURL)
    }

    private func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

private extension JSONDecoder {
    static var dated: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
