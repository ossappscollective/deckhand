import Foundation

/// When the host may give an extension its endpoint again.
///
/// The extension asks for it with a Darwin notification, which any local process can post, and every hand-out makes the extension
/// replace its working connection (transfers in flight on the old one fail). So a request is dropped while a hand-out for the device
/// is running, and when one succeeded a moment ago; the extension asks again by itself if it still needs the endpoint.
struct EndpointHandoutThrottle {
    /// How long after a hand-out that worked another one asked for by the extension is ignored. The extension itself asks at most once
    /// every two seconds.
    var minimumInterval: TimeInterval = 3
    private var running: Set<String> = []
    private var lastSuccess: [String: Date] = [:]

    /// Whether a hand-out for the device may start now. `requested` is true for one the extension asked for (the throttled kind); the
    /// host's own (a device just added, a connection lost for a minute) only waits for one that is running.
    mutating func begin(_ serial: String, now: Date = Date(), requested: Bool) -> Bool {
        guard !running.contains(serial) else { return false }
        if requested, let last = lastSuccess[serial], now.timeIntervalSince(last) < minimumInterval { return false }
        running.insert(serial)
        return true
    }

    mutating func end(_ serial: String, succeeded: Bool, now: Date = Date()) {
        running.remove(serial)
        if succeeded { lastSuccess[serial] = now }
    }

    mutating func forget(_ serial: String) {
        running.remove(serial)
        lastSuccess[serial] = nil
    }
}
