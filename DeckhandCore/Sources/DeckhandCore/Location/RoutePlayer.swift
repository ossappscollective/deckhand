import Foundation

/// How fast a device goes along a path.
public enum RoutePace: Equatable, Sendable {
    /// The same speed all the way, in metres per second.
    case fixed(Double)
    /// The path's own timing: what a GPX file recorded, or what the router estimated for each road.
    case recorded
}

/// The places of a route in order, with the distance from the start to each, and the time it took to reach each when the
/// path knows it.
public struct RoutePath: Equatable, Sendable {
    /// What is taken for the speed on a stretch a file says is slower: a recorded stop is kept by its times, but a speed of
    /// zero with no times would never end.
    public static let slowest = 0.3

    public let points: [GeoPoint]
    /// Metres from the start to each point.
    public let cumulative: [Double]
    /// Seconds from the start to each point, never going back; nil when the path has no timing of its own.
    public let recordedTimes: [Double]?

    public init(points: [GeoPoint], times: [Double]? = nil) {
        self.points = points
        var distance = 0.0
        var cumulative: [Double] = []
        for (index, point) in points.enumerated() {
            if index > 0 { distance += Geo.distance(from: points[index - 1], to: point) }
            cumulative.append(distance)
        }
        self.cumulative = cumulative
        if let times, times.count == points.count, points.count > 1 {
            var last = 0.0
            recordedTimes = times.map { value in
                last = max(last, value.isFinite ? value : last)
                return last
            }
        } else {
            recordedTimes = nil
        }
    }

    /// Metres.
    public var length: Double { cumulative.last ?? 0 }

    /// Seconds at the path's own pace.
    public var duration: Double? { recordedTimes?.last }

    public var hasRecordedPace: Bool { (duration ?? 0) > 0 }

    /// Whether there is anywhere to go.
    public var isPlayable: Bool { points.count > 1 && length > 0 }

    /// Seconds from the start to each point at this pace.
    func timeline(for pace: RoutePace) -> [Double] {
        switch pace {
        case .recorded:
            if let recordedTimes, hasRecordedPace { return recordedTimes }
            return timeline(for: .fixed(Self.defaultSpeed))
        case .fixed(let speed):
            let value = max(speed, 0.01)
            return cumulative.map { $0 / value }
        }
    }

    /// A walking pace, for a path that was asked to follow a timing it does not have.
    static let defaultSpeed = 1.4

    /// The index of the last point at or before `value` in a list that never goes down, so that a stretch always has an end:
    /// `0...count - 2`.
    static func segment(of value: Double, in list: [Double]) -> Int {
        guard list.count > 1 else { return 0 }
        var low = 0, high = list.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if list[middle] <= value { low = middle } else { high = middle - 1 }
        }
        return min(low, list.count - 2)
    }
}

/// What a device is told at one moment of a route.
public struct PlaybackSample: Equatable, Sendable {
    public var point: GeoPoint
    /// Degrees from north, the way the device is going.
    public var bearing: Double
    /// Metres per second, as simulated (a faster playback is a faster device).
    public var speed: Double
    /// Metres along the path.
    public var distance: Double
    /// 0 up to 1 by distance.
    public var fraction: Double
    /// How many points of the path are behind.
    public var passed: Int
}

/// Moves along a path as time goes: an engine with no clock of its own, so it plays exactly the same in a test as for real.
public struct RoutePlayer: Sendable {
    public enum Repeat: String, Codable, CaseIterable, Sendable {
        case once, loop, backAndForth
    }

    public private(set) var path: RoutePath
    public private(set) var pace: RoutePace
    /// How many seconds of the route go by in one second.
    public var factor = 1.0
    public var repeatMode = Repeat.once
    /// Seconds into the route at its pace.
    public private(set) var time = 0.0
    /// Going back (only with `backAndForth`).
    public private(set) var isReversed = false
    /// Whether a route that is played once is over.
    public private(set) var isFinished = false
    /// How many times the end was reached and played again.
    public private(set) var laps = 0

    private var timeline: [Double]
    private var bearings: [Double]

    public init(path: RoutePath, pace: RoutePace) {
        self.path = path
        self.pace = pace
        timeline = path.timeline(for: pace)
        bearings = Self.bearings(of: path)
    }

    /// Seconds the whole route takes at this pace and a speed factor of 1.
    public var duration: Double { timeline.last ?? 0 }

    public var isPlayable: Bool { path.isPlayable && duration > 0 }

    public mutating func advance(by seconds: Double) {
        guard isPlayable, seconds > 0, !isFinished else { return }
        time += seconds * max(factor, 0.001) * (isReversed ? -1 : 1)
        let end = duration
        // a step may go round the route several times (a high factor, a short route)
        while time >= end || time < 0 {
            if isReversed {
                if time >= 0 { break }
                time = -time
                isReversed = false
                laps += 1
            } else if time >= end {
                switch repeatMode {
                case .once:
                    time = end
                    isFinished = true
                    return
                case .loop:
                    time -= end
                    laps += 1
                case .backAndForth:
                    time = 2 * end - time
                    isReversed = true
                }
            } else {
                break
            }
        }
    }

    /// Goes to a share of the route by distance, and back to going forward.
    public mutating func seek(fraction: Double) {
        isFinished = false
        isReversed = false
        time = time(atDistance: min(max(fraction, 0), 1) * path.length)
    }

    public mutating func restart() {
        time = 0
        isReversed = false
        isFinished = false
        laps = 0
    }

    /// Changes the pace and keeps the place.
    public mutating func setPace(_ newPace: RoutePace) {
        let distance = sample().distance
        pace = newPace
        timeline = path.timeline(for: newPace)
        time = time(atDistance: distance)
    }

    public func sample() -> PlaybackSample {
        guard let first = path.points.first else {
            return PlaybackSample(point: GeoPoint(latitude: 0, longitude: 0), bearing: 0, speed: 0, distance: 0, fraction: 0, passed: 0)
        }
        guard isPlayable else {
            return PlaybackSample(point: first, bearing: 0, speed: 0, distance: 0, fraction: 0, passed: 1)
        }
        let index = RoutePath.segment(of: time, in: timeline)
        let start = timeline[index], end = timeline[index + 1]
        let fraction = end > start ? min(max((time - start) / (end - start), 0), 1) : 1
        let from = path.points[index], to = path.points[index + 1]
        let length = path.cumulative[index + 1] - path.cumulative[index]
        let distance = path.cumulative[index] + fraction * length
        let moving = end > start && !isFinished
        var bearing = bearings[index]
        if isReversed { bearing = Geo.normalized(bearing + 180) }
        return PlaybackSample(
            point: Geo.interpolate(from: from, to: to, fraction: fraction),
            bearing: bearing,
            speed: moving ? length / (end - start) * max(factor, 0.001) : 0,
            distance: distance,
            fraction: path.length > 0 ? distance / path.length : 0,
            passed: fraction >= 1 ? index + 2 : index + 1)
    }

    private func time(atDistance distance: Double) -> Double {
        guard path.points.count > 1 else { return 0 }
        let index = RoutePath.segment(of: distance, in: path.cumulative)
        let length = path.cumulative[index + 1] - path.cumulative[index]
        let fraction = length > 0 ? min(max((distance - path.cumulative[index]) / length, 0), 1) : 0
        return timeline[index] + fraction * (timeline[index + 1] - timeline[index])
    }

    /// The bearing of each stretch; one with no length (the same place twice) takes the one before it, or after it at the start.
    private static func bearings(of path: RoutePath) -> [Double] {
        guard path.points.count > 1 else { return [] }
        var result: [Double?] = []
        for index in 0..<path.points.count - 1 {
            let from = path.points[index], to = path.points[index + 1]
            result.append(Geo.distance(from: from, to: to) > 0.01 ? Geo.bearing(from: from, to: to) : nil)
        }
        var last: Double?
        for index in result.indices {
            if let value = result[index] { last = value } else { result[index] = last }
        }
        var next: Double?
        for index in result.indices.reversed() {
            if let value = result[index] { next = value } else { result[index] = next }
        }
        return result.map { $0 ?? 0 }
    }
}
