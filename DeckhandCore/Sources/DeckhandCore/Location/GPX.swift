import Foundation

/// One recorded position of a track: where, and when and how fast when the file says.
public struct GPXPoint: Equatable, Sendable {
    public var point: GeoPoint
    public var time: Date?
    /// Metres per second, from a `<speed>` element (the GPX 1.0 one, or a track-point extension's).
    public var speed: Double?

    public init(point: GeoPoint, time: Date? = nil, speed: Double? = nil) {
        self.point = point
        self.time = time
        self.speed = speed
    }
}

/// A track (what was driven) or a route (what is planned): the points of its segments in order.
public struct GPXTrack: Equatable, Sendable {
    public var name: String?
    public var points: [GPXPoint]

    public init(name: String?, points: [GPXPoint]) {
        self.name = name
        self.points = points
    }

    /// The path a device is moved along. When the file has times, the path keeps them, and a device moves as it did; with
    /// only speeds, each stretch takes as long as it takes at that speed; with neither, the path has no pace of its own.
    public var path: RoutePath {
        let places = points.map(\.point)
        guard let first = points.first else { return RoutePath(points: []) }
        if let start = first.time, points.allSatisfy({ $0.time != nil }) {
            return RoutePath(points: places, times: points.map { max(0, ($0.time ?? start).timeIntervalSince(start)) })
        }
        guard points.contains(where: { ($0.speed ?? 0) > 0 }) else { return RoutePath(points: places) }
        // a point without a speed takes the one before it
        var known: [Double] = []
        var last = points.first { ($0.speed ?? 0) > 0 }?.speed ?? 1
        for point in points {
            if let speed = point.speed, speed >= 0 { last = speed }
            known.append(last)
        }
        var times = [0.0]
        for index in 1..<places.count {
            let speed = max((known[index - 1] + known[index]) / 2, RoutePath.slowest)
            times.append(times[index - 1] + Geo.distance(from: places[index - 1], to: places[index]) / speed)
        }
        return RoutePath(points: places, times: times)
    }

    public var length: Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + Geo.distance(from: $1.0.point, to: $1.1.point) }
    }

    public var duration: Double? {
        guard let first = points.first?.time, let last = points.last?.time, last > first else { return nil }
        return last.timeIntervalSince(first)
    }
}

public struct GPXWaypoint: Equatable, Sendable {
    public var name: String?
    public var point: GeoPoint

    public init(name: String?, point: GeoPoint) {
        self.name = name
        self.point = point
    }
}

public struct GPXDocument: Equatable, Sendable {
    public var name: String?
    public var tracks: [GPXTrack] = []
    public var routes: [GPXTrack] = []
    public var waypoints: [GPXWaypoint] = []

    /// What to play: the track with most points, else the route with most, else nothing (the waypoints are places, not a way).
    public var primary: GPXTrack? {
        func largest(_ list: [GPXTrack]) -> GPXTrack? { list.filter { $0.points.count > 1 }.max { $0.points.count < $1.points.count } }
        return largest(tracks) ?? largest(routes)
    }
}

public enum GPXError: Error, LocalizedError, Equatable {
    case notGPX
    case empty

    public var errorDescription: String? {
        switch self {
        case .notGPX: "This is not a GPX file"
        case .empty: "The GPX file has no track, route or waypoints"
        }
    }
}

public enum GPX {
    public static func parse(_ data: Data) throws -> GPXDocument {
        let reader = GPXReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldProcessNamespaces = false
        guard parser.parse(), reader.sawRoot else { throw GPXError.notGPX }
        let document = reader.document
        guard !document.tracks.isEmpty || !document.routes.isEmpty || !document.waypoints.isEmpty else { throw GPXError.empty }
        return document
    }

    /// A track as a GPX file, with the times and speeds when the path has them, and the waypoints as `<wpt>`.
    public static func write(name: String, path: RoutePath, waypoints: [GeoPoint] = [], start: Date = Date(timeIntervalSince1970: 0)) -> Data {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let formatter = ISO8601DateFormatter()
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<gpx version=\"1.1\" creator=\"Deckhand\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n"
        xml += "  <metadata><name>\(escape(name))</name></metadata>\n"
        for (index, waypoint) in waypoints.enumerated() {
            xml += "  <wpt lat=\"\(Geo.format(waypoint.latitude))\" lon=\"\(Geo.format(waypoint.longitude))\"><name>\(index + 1)</name></wpt>\n"
        }
        xml += "  <trk>\n    <name>\(escape(name))</name>\n    <trkseg>\n"
        for (index, point) in path.points.enumerated() {
            xml += "      <trkpt lat=\"\(Geo.format(point.latitude))\" lon=\"\(Geo.format(point.longitude))\">"
            if let elevation = point.elevation { xml += "<ele>\(Geo.format(elevation, digits: 1))</ele>" }
            if let times = path.recordedTimes {
                xml += "<time>\(formatter.string(from: start.addingTimeInterval(times[index])))</time>"
            }
            xml += "</trkpt>\n"
        }
        xml += "    </trkseg>\n  </trk>\n</gpx>\n"
        return Data(xml.utf8)
    }
}

private final class GPXReader: NSObject, XMLParserDelegate {
    var document = GPXDocument()
    var sawRoot = false

    private var stack: [String] = []
    private var text = ""
    private var current: GPXTrack?
    private var point: GPXPoint?
    private var waypoint: GPXWaypoint?

    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let plain = ISO8601DateFormatter()

    private func date(_ string: String) -> Date? {
        let value = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return fractional.date(from: value) ?? plain.date(from: value)
    }

    /// `gpxtpx:speed` and `speed` are the same thing.
    private func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                attributes attributeDict: [String: String]) {
        let name = local(elementName)
        stack.append(name)
        text = ""
        switch name {
        case "gpx": sawRoot = true
        case "trk", "rte": current = GPXTrack(name: nil, points: [])
        case "trkpt", "rtept":
            point = Self.coordinate(attributeDict).map { GPXPoint(point: $0) }
        case "wpt":
            waypoint = Self.coordinate(attributeDict).map { GPXWaypoint(name: nil, point: $0) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let name = local(elementName)
        defer { stack.removeLast() }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = stack.dropLast().last
        switch name {
        case "name":
            guard !value.isEmpty else { break }
            if parent == "trkpt" || parent == "rtept" { break }
            if parent == "wpt" { waypoint?.name = value }
            else if parent == "trk" || parent == "rte" { current?.name = value }
            else if parent == "metadata" || parent == "gpx" { document.name = document.name ?? value }
        case "ele": if let elevation = Double(value) { point?.point.elevation = elevation; waypoint?.point.elevation = elevation }
        case "time": if point != nil { point?.time = date(value) }
        case "speed": if point != nil, let speed = Double(value), speed >= 0 { point?.speed = speed }
        case "trkpt", "rtept":
            if let point { current?.points.append(point) }
            point = nil
        case "wpt":
            if let waypoint { document.waypoints.append(waypoint) }
            waypoint = nil
        case "trk", "rte":
            if let finished = current, !finished.points.isEmpty {
                if name == "trk" { document.tracks.append(finished) } else { document.routes.append(finished) }
            }
            current = nil
        default: break
        }
    }

    private static func coordinate(_ attributes: [String: String]) -> GeoPoint? {
        guard let latitude = attributes["lat"].flatMap(Double.init), let longitude = attributes["lon"].flatMap(Double.init) else { return nil }
        let point = GeoPoint(latitude: latitude, longitude: longitude)
        return point.isValid ? point : nil
    }
}
