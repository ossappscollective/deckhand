import Foundation

/// A place on Earth, in degrees, with an optional height in metres above sea level.
public struct GeoPoint: Codable, Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var elevation: Double?

    public init(latitude: Double, longitude: Double, elevation: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.elevation = elevation
    }

    /// Whether this is a place that exists: GPS receivers never report anything else.
    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

/// Distances and directions on the sphere. Routes are short next to the Earth, so the sphere is as exact as a phone needs.
public enum Geo {
    public static let earthRadius = 6_371_008.8

    private static func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
    private static func degrees(_ radians: Double) -> Double { radians * 180 / .pi }

    /// The distance in metres along the surface (haversine).
    public static func distance(from a: GeoPoint, to b: GeoPoint) -> Double {
        let lat1 = radians(a.latitude), lat2 = radians(b.latitude)
        let dLat = lat2 - lat1
        let dLon = radians(b.longitude - a.longitude)
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadius * asin(min(1, sqrt(h)))
    }

    /// The compass bearing to go from `a` to `b`, in degrees from north, clockwise, 0 up to 360.
    public static func bearing(from a: GeoPoint, to b: GeoPoint) -> Double {
        let lat1 = radians(a.latitude), lat2 = radians(b.latitude)
        let dLon = radians(b.longitude - a.longitude)
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        return normalized(degrees(atan2(y, x)))
    }

    /// Where you arrive by going `distance` metres from `origin` along `bearing`.
    public static func destination(from origin: GeoPoint, bearing: Double, distance: Double) -> GeoPoint {
        let angular = distance / earthRadius
        let theta = radians(bearing)
        let lat1 = radians(origin.latitude), lon1 = radians(origin.longitude)
        let lat2 = asin(sin(lat1) * cos(angular) + cos(lat1) * sin(angular) * cos(theta))
        let lon2 = lon1 + atan2(sin(theta) * sin(angular) * cos(lat1), cos(angular) - sin(lat1) * sin(lat2))
        var longitude = degrees(lon2)
        longitude = (longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        return GeoPoint(latitude: degrees(lat2), longitude: longitude, elevation: origin.elevation)
    }

    /// The point `fraction` of the way from `a` to `b`, on the straight line between them in degrees: exact enough for the
    /// stretch between two points of a route, and it never crosses the antimeridian the long way.
    public static func interpolate(from a: GeoPoint, to b: GeoPoint, fraction: Double) -> GeoPoint {
        let t = min(max(fraction, 0), 1)
        var dLon = b.longitude - a.longitude
        if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        var longitude = a.longitude + dLon * t
        if longitude > 180 { longitude -= 360 } else if longitude < -180 { longitude += 360 }
        var elevation: Double?
        switch (a.elevation, b.elevation) {
        case let (x?, y?): elevation = x + (y - x) * t
        case let (x?, nil): elevation = x
        case let (nil, y?): elevation = y
        default: elevation = nil
        }
        return GeoPoint(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: longitude, elevation: elevation)
    }

    /// 0 up to 360, whatever angle comes in.
    public static func normalized(_ bearing: Double) -> Double {
        let value = bearing.truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }

    /// A coordinate for a command line: no exponent (`1e-05` is not a number to `simctl`), no zeros at the end.
    public static func format(_ value: Double, digits: Int = 7) -> String {
        var text = String(format: "%.\(digits)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    public static func kilometresPerHour(fromMetresPerSecond speed: Double) -> Double { speed * 3.6 }
    public static func metresPerSecond(fromKilometresPerHour speed: Double) -> Double { speed / 3.6 }
    public static func knots(fromMetresPerSecond speed: Double) -> Double { speed * 3600 / 1852 }
}

// MARK: Text

extension GeoPoint {
    /// A place written the way people paste it: `48.8584, 2.2945`, `48.8584 2.2945`, `48.8584° N, 2.2945° E`, `geo:48.8584,2.2945`,
    /// or a map link with `@48.8584,2.2945` or `?q=48.8584,2.2945`. Nil when it is not a place.
    public static func parse(_ text: String) -> GeoPoint? {
        var source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return nil }
        if let match = source.firstMatch(of: /(?:@|[?&](?:q|ll|query)=)\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)/) {
            source = "\(match.1),\(match.2)"
        } else if source.lowercased().hasPrefix("geo:") {
            source = String(source.dropFirst(4)).split(whereSeparator: { $0 == ";" || $0 == "?" }).first.map(String.init) ?? ""
        }
        // `48.8584° N, 2.2945° E`: the letters give the signs
        let hemispheres = source.matches(of: /(\d+(?:[.,]\d+)?)\s*°?\s*([NSEW])\b/.ignoresCase())
        if hemispheres.count == 2 {
            var latitude: Double?, longitude: Double?
            for match in hemispheres {
                guard let value = Double(match.1.replacingOccurrences(of: ",", with: ".")) else { return nil }
                switch match.2.uppercased() {
                case "N": latitude = value
                case "S": latitude = -value
                case "E": longitude = value
                default: longitude = -value
                }
            }
            guard let latitude, let longitude else { return nil }
            let point = GeoPoint(latitude: latitude, longitude: longitude)
            return point.isValid ? point : nil
        }
        func number(_ text: some StringProtocol) -> Double? {
            Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        // `48.8584, 2.2945` or `48.8584; 2.2945`, then `48.8584 2.2945` (where a comma may be the decimal separator)
        var parts = source.split(whereSeparator: { $0 == "," || $0 == ";" })
        if parts.count != 2 { parts = source.split(whereSeparator: \.isWhitespace) }
        guard parts.count == 2, let latitude = number(parts[0]), let longitude = number(parts[1]) else { return nil }
        let point = GeoPoint(latitude: latitude, longitude: longitude)
        return point.isValid ? point : nil
    }

    /// `48.858400, 2.294500`, for a field or the clipboard.
    public var text: String { String(format: "%.6f, %.6f", latitude, longitude) }
}

// MARK: Polyline

/// Google's encoded polyline format, which Valhalla writes with six decimals.
public enum Polyline {
    public static func decode(_ encoded: String, precision: Int = 6) -> [GeoPoint] {
        let factor = pow(10.0, Double(precision))
        let bytes = Array(encoded.utf8)
        var index = 0, latitude = 0, longitude = 0
        var points: [GeoPoint] = []
        func next() -> Int? {
            var result = 0, shift = 0
            while index < bytes.count {
                let byte = Int(bytes[index]) - 63
                index += 1
                guard byte >= 0 else { return nil }
                result |= (byte & 0x1f) << shift
                shift += 5
                if byte < 0x20 { return (result & 1) != 0 ? ~(result >> 1) : result >> 1 }
                if shift > 60 { return nil }
            }
            return nil
        }
        while index < bytes.count {
            guard let dLat = next(), let dLon = next() else { break }
            latitude += dLat
            longitude += dLon
            points.append(GeoPoint(latitude: Double(latitude) / factor, longitude: Double(longitude) / factor))
        }
        return points
    }

    public static func encode(_ points: [GeoPoint], precision: Int = 6) -> String {
        let factor = pow(10.0, Double(precision))
        var output = ""
        var lastLat = 0, lastLon = 0
        func write(_ value: Int) {
            var number = value < 0 ? ~(value << 1) : value << 1
            while number >= 0x20 {
                output.unicodeScalars.append(Unicode.Scalar(UInt8((0x20 | (number & 0x1f)) + 63)))
                number >>= 5
            }
            output.unicodeScalars.append(Unicode.Scalar(UInt8(number + 63)))
        }
        for point in points {
            let lat = Int((point.latitude * factor).rounded()), lon = Int((point.longitude * factor).rounded())
            write(lat - lastLat)
            write(lon - lastLon)
            lastLat = lat
            lastLon = lon
        }
        return output
    }
}
