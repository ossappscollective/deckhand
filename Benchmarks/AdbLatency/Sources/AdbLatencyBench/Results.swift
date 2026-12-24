import Foundation

/// What one measured operation looks like on disk: every sample, in the operation's unit, and the summary of them.
/// `error` is set when the operation could not run at all (a link that died mid-run): the samples are then empty.
struct OpResult: Codable {
    let name: String
    /// `µs`, `ms`, `s` or `MiB/s`.
    let unit: String
    let note: String
    let samples: [Double]
    let summary: Summary
    let error: String?

    init(name: String, unit: String, note: String, samples: [Double], error: String? = nil) {
        self.name = name
        self.unit = unit
        self.note = note
        self.samples = samples
        self.summary = Summary(samples: samples)
        self.error = error
    }
}

/// The statistics one operation is read by.
struct Summary: Codable {
    let n: Int
    let mean: Double
    let p50: Double
    let p95: Double
    let minimum: Double
    let maximum: Double

    init(samples: [Double]) {
        let sorted = samples.sorted()
        n = sorted.count
        if sorted.isEmpty {
            (mean, p50, p95, minimum, maximum) = (0, 0, 0, 0, 0)
        } else {
            mean = samples.reduce(0, +) / Double(sorted.count)
            p50 = Summary.percentile(sorted, 0.5)
            p95 = Summary.percentile(sorted, 0.95)
            minimum = sorted[0]
            maximum = sorted[sorted.count - 1]
        }
    }

    /// Nearest-rank percentile of an already sorted array.
    private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = max(0, min(sorted.count - 1, Int(ceil(fraction * Double(sorted.count))) - 1))
        return sorted[rank]
    }
}

/// What a simulated link adds to every operation, so an emulator can stand in for a phone's USB or Wi-Fi.
struct Simulation: Codable {
    let rttMs: Double
    let bwMiBps: Double?
}

/// One whole pass of the benchmark against one transport.
struct RunResult: Codable {
    let label: String
    let serial: String
    /// `emulator`, `tcp` or `usb`.
    let transport: String
    let deviceModel: String
    let simulated: Simulation?
    let started: String
    let host: String
    let adbVersion: String
    let ops: [OpResult]

    func op(_ name: String) -> OpResult? { ops.first { $0.name == name } }
}