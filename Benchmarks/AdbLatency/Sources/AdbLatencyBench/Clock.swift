import Darwin

/// The clock of the benchmark: `CLOCK_UPTIME_RAW`, monotonic and unsleeping.
func monotonicNs() -> Int64 {
    var now = timespec()
    clock_gettime(CLOCK_UPTIME_RAW, &now)
    return Int64(now.tv_sec) * 1_000_000_000 + Int64(now.tv_nsec)
}

/// Sleeps for a fraction of a millisecond and survives a signal.
func sleepMs(_ milliseconds: Double) {
    guard milliseconds > 0 else { return }
    let wholeSeconds = Int(milliseconds / 1000)
    var request = timespec(tv_sec: wholeSeconds,
                           tv_nsec: Int(((milliseconds - Double(wholeSeconds) * 1000) * 1_000_000).rounded()))
    var remaining = timespec()
    while nanosleep(&request, &remaining) == -1, errno == EINTR { request = remaining }
}

/// A tiny deterministic generator, so every run scrubs the same offsets of the big file.
struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// What the report calls the machine it ran on.
enum Host {
    static var description: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var size: size_t = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var machine = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        let name = machine.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return "macOS \(version.majorVersion).\(version.minorVersion) \(String(decoding: name, as: UTF8.self))"
    }
}

import Foundation
