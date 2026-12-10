import Foundation

/// What is sent to a device as its position: a place, and how it moves when it does.
public struct LocationSample: Equatable, Sendable {
    public var point: GeoPoint
    /// Metres per second; nil for a place the device is simply at.
    public var speed: Double?
    /// Degrees from north; nil when the device is not going anywhere.
    public var bearing: Double?

    public init(point: GeoPoint, speed: Double? = nil, bearing: Double? = nil) {
        self.point = point
        self.speed = speed
        self.bearing = bearing
    }
}

/// A random generator that gives the same numbers for the same seed, so noise can be tested (and replayed).
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The wobble of a real GPS fix: the error is not new at each fix but drifts, so it is a correlated walk around the true place
/// whose spread is `meters`.
public struct GPSNoise: Sendable {
    /// The spread of the error in metres (one standard deviation); 0 is a perfect fix.
    public var meters: Double
    private var generator: SplitMix64
    private var east = 0.0
    private var north = 0.0
    /// How much of the last error is kept: near 1 drifts slowly like a poor sky view, lower jumps about.
    private let memory = 0.85

    public init(meters: Double = 0, seed: UInt64 = UInt64.random(in: .min ... .max)) {
        self.meters = meters
        generator = SplitMix64(seed: seed)
    }

    public mutating func apply(to sample: LocationSample) -> LocationSample {
        guard meters > 0 else {
            east = 0
            north = 0
            return sample
        }
        let fresh = (1 - memory * memory).squareRoot()
        east = memory * east + fresh * gaussian() * meters
        north = memory * north + fresh * gaussian() * meters
        let distance = (east * east + north * north).squareRoot()
        guard distance > 0 else { return sample }
        var noisy = sample
        let direction = Geo.normalized(atan2(east, north) * 180 / .pi)
        noisy.point = Geo.destination(from: sample.point, bearing: direction, distance: distance)
        return noisy
    }

    /// Box–Muller.
    private mutating func gaussian() -> Double {
        let u1 = max(Double.random(in: 0..<1, using: &generator), 1e-12)
        let u2 = Double.random(in: 0..<1, using: &generator)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}
