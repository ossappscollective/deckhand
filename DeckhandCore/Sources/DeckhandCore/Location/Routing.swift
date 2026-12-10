import Foundation

/// An HTTP request answered by its body and status, so the services here can be tested without a network.
public typealias HTTPFetch = @Sendable (URLRequest) async throws -> (data: Data, status: Int)

public enum HTTP {
    public static let live: HTTPFetch = { request in
        var request = request
        request.timeoutInterval = 20
        request.setValue("Deckhand (https://github.com/ossappscollective/deckhand)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// How a route is found between the places that were chosen.
public enum RoutingProfile: String, Codable, CaseIterable, Sendable {
    case auto, motorcycle, bicycle, pedestrian, truck, bus
    /// No router: straight lines from place to place.
    case straight

    public var title: String {
        switch self {
        case .auto: "Car"
        case .motorcycle: "Motorbike"
        case .bicycle: "Bicycle"
        case .pedestrian: "Walking"
        case .truck: "Truck"
        case .bus: "Bus"
        case .straight: "Straight lines"
        }
    }

    public var symbol: String {
        switch self {
        case .auto: "car.fill"
        case .motorcycle: "motorcycle.fill"
        case .bicycle: "bicycle"
        case .pedestrian: "figure.walk"
        case .truck: "box.truck.fill"
        case .bus: "bus.fill"
        case .straight: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }

    /// Valhalla's name for it.
    var costing: String? { self == .straight ? nil : rawValue }

    /// The speed that suits it when a fixed one is chosen, in kilometres per hour.
    public var typicalSpeed: Double {
        switch self {
        case .auto, .motorcycle: 50
        case .truck, .bus: 40
        case .bicycle: 18
        case .pedestrian: 5
        case .straight: 50
        }
    }
}

/// A way found by the router: its shape, and when each point of it is reached at the pace of the roads.
public struct RoutedTrip: Equatable, Sendable {
    public var points: [GeoPoint]
    /// Seconds from the start to each point; nil for straight lines, which have no road to set a pace.
    public var times: [Double]?
    public var path: RoutePath { RoutePath(points: points, times: times) }
}

public enum RoutingError: Error, LocalizedError, Equatable {
    case tooFewPlaces
    case server(String)
    case badAnswer

    public var errorDescription: String? {
        switch self {
        case .tooFewPlaces: "Choose at least two places"
        case .server(let message): message
        case .badAnswer: "The routing server's answer could not be read"
        }
    }
}

/// Finds roads with a Valhalla server. The public one of the OpenStreetMap community is the default; it is shared, so it asks
/// for light use, and a server of your own can be set in the settings.
public struct Routing: Sendable {
    public static let publicServer = URL(string: "https://valhalla1.openstreetmap.de")!

    public let baseURL: URL
    private let fetch: HTTPFetch

    public init(baseURL: URL = Routing.publicServer, fetch: @escaping HTTPFetch = HTTP.live) {
        self.baseURL = baseURL
        self.fetch = fetch
    }

    public func route(through places: [GeoPoint], profile: RoutingProfile) async throws -> RoutedTrip {
        guard places.count > 1 else { throw RoutingError.tooFewPlaces }
        guard let costing = profile.costing else { return RoutedTrip(points: places, times: nil) }
        var request = URLRequest(url: baseURL.appendingPathComponent("route"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.body(places: places, costing: costing)
        let (data, status) = try await fetch(request)
        return try Self.parse(data, status: status)
    }

    static func body(places: [GeoPoint], costing: String) -> Data {
        let locations = places.map { ["lat": $0.latitude, "lon": $0.longitude] }
        let body: [String: Any] = [
            "locations": locations,
            "costing": costing,
            "directions_type": "maneuvers",
            "directions_options": ["units": "kilometers"]
        ]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    static func parse(_ data: Data, status: Int) throws -> RoutedTrip {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw status == 200 ? RoutingError.badAnswer : RoutingError.server("The routing server answered \(status)")
        }
        if let message = root["error"] as? String { throw RoutingError.server(message) }
        guard let trip = root["trip"] as? [String: Any], let legs = trip["legs"] as? [[String: Any]], !legs.isEmpty else {
            throw RoutingError.badAnswer
        }
        var points: [GeoPoint] = []
        var times: [Double] = []
        for leg in legs {
            guard let shape = leg["shape"] as? String else { throw RoutingError.badAnswer }
            let legPoints = Polyline.decode(shape)
            guard !legPoints.isEmpty else { throw RoutingError.badAnswer }
            let legTimes = Self.times(of: leg["maneuvers"] as? [[String: Any]] ?? [], along: legPoints)
            let offset = times.last ?? 0
            // a leg starts where the one before it ended
            let skip = points.isEmpty ? 0 : 1
            points += legPoints.dropFirst(skip)
            times += legTimes.dropFirst(skip).map { $0 + offset }
        }
        return RoutedTrip(points: points, times: points.count > 1 ? times : nil)
    }

    /// Valhalla times each manoeuvre (a stretch of the shape between two of its indexes) and not each point: inside one, the
    /// time is shared out by distance.
    static func times(of maneuvers: [[String: Any]], along points: [GeoPoint]) -> [Double] {
        var times = [Double](repeating: 0, count: points.count)
        var elapsed = 0.0
        var covered = 0
        for maneuver in maneuvers {
            guard let begin = maneuver["begin_shape_index"] as? Int, let end = maneuver["end_shape_index"] as? Int,
                  begin >= 0, end < points.count, end >= begin, let time = (maneuver["time"] as? NSNumber)?.doubleValue else { continue }
            if end > begin {
                var lengths: [Double] = []
                for index in begin..<end { lengths.append(Geo.distance(from: points[index], to: points[index + 1])) }
                let total = lengths.reduce(0, +)
                var run = 0.0
                for (offset, length) in lengths.enumerated() {
                    run += length
                    let share = total > 0 ? run / total : Double(offset + 1) / Double(lengths.count)
                    times[begin + offset + 1] = elapsed + time * share
                }
            }
            elapsed += time
            covered = max(covered, end)
        }
        if covered < points.count - 1 {
            for index in (covered + 1)..<points.count { times[index] = elapsed }
        }
        return times
    }
}

/// A place that was found by name.
public struct Place: Equatable, Identifiable, Sendable {
    public var id: String { "\(name)@\(point.text)" }
    public var name: String
    public var detail: String
    public var point: GeoPoint
}

/// Finds places by name with Photon, which is built on OpenStreetMap and is meant for search as you type.
public struct PlaceSearch: Sendable {
    public static let publicServer = URL(string: "https://photon.komoot.io")!

    private let baseURL: URL
    private let fetch: HTTPFetch

    public init(baseURL: URL = PlaceSearch.publicServer, fetch: @escaping HTTPFetch = HTTP.live) {
        self.baseURL = baseURL
        self.fetch = fetch
    }

    /// `near` puts the places close to it first.
    public func search(_ query: String, near: GeoPoint? = nil) async throws -> [Place] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var components = URLComponents(url: baseURL.appendingPathComponent("api"), resolvingAgainstBaseURL: false) else { return [] }
        components.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: "6")]
        if let near {
            components.queryItems? += [URLQueryItem(name: "lat", value: Geo.format(near.latitude, digits: 4)),
                                       URLQueryItem(name: "lon", value: Geo.format(near.longitude, digits: 4))]
        }
        guard let url = components.url else { return [] }
        let (data, status) = try await fetch(URLRequest(url: url))
        guard status == 200 else { throw RoutingError.server("The search server answered \(status)") }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> [Place] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let features = root["features"] as? [[String: Any]] else { throw RoutingError.badAnswer }
        return features.compactMap { feature in
            guard let coordinates = (feature["geometry"] as? [String: Any])?["coordinates"] as? [Double], coordinates.count >= 2,
                  let properties = feature["properties"] as? [String: Any] else { return nil }
            let point = GeoPoint(latitude: coordinates[1], longitude: coordinates[0])
            guard point.isValid else { return nil }
            func value(_ key: String) -> String? { (properties[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let street = [value("street"), value("housenumber")].compactMap { $0 }.joined(separator: " ")
            let name = value("name") ?? (street.isEmpty ? nil : street) ?? value("city") ?? "Place"
            var parts: [String] = []
            if value("name") != nil, !street.isEmpty { parts.append(street) }
            for key in ["city", "state", "country"] {
                if let part = value(key), part != name, !parts.contains(part) { parts.append(part) }
            }
            return Place(name: name, detail: parts.joined(separator: ", "), point: point)
        }
    }
}
