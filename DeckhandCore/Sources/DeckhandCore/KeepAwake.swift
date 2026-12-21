import Foundation

/// How long a real iPhone is kept from locking, and how often it is told someone is there. The phone locks after the Auto-Lock delay
/// set in its Settings (30 seconds at the shortest): a press every twenty seconds is what keeps that from running out.
public enum KeepAwakeSetting {
    public static let intervalKey = "keepAwakeInterval"
    public static let minutesKey = "keepAwakeMinutes"

    public static let defaultInterval = 20
    public static let defaultMinutes = 30

    /// Seconds between two presses, from what was stored: five seconds at the least (more is a flood), five minutes at the most (the phone
    /// has locked before the next one), and the default for what is not a number of seconds.
    public static func interval(stored: Int?) -> Duration {
        guard let stored, stored > 0 else { return .seconds(defaultInterval) }
        return .seconds(min(max(stored, 5), 300))
    }

    /// How long a hold lasts, from a stored number of minutes: a day at the most, so a forgotten hold does not keep a phone lit for good.
    public static func duration(stored: Int?) -> Duration {
        guard let stored, stored > 0 else { return .seconds(defaultMinutes * 60) }
        return .seconds(min(stored, 24 * 60) * 60)
    }

    public static var interval: Duration { interval(stored: UserDefaults.standard.object(forKey: intervalKey) as? Int) }
    public static var duration: Duration { duration(stored: UserDefaults.standard.object(forKey: minutesKey) as? Int) }
}

/// Keeps phones from locking: presses a key on each at an interval, for a time that is up on its own, so an assistant that stops
/// without saying so does not leave a phone lit. What is pressed, and how, is the caller's (`ping`, which says whether the phone took it).
public actor KeepAwake {
    public static let shared = KeepAwake()

    /// What is being done for a phone.
    public struct Hold: Sendable, Equatable {
        public let until: Date
        public let interval: Duration
    }

    /// Presses missed in a row before the phone is let go: it is off, out of reach or busy, and presses are not helping.
    static let missesAllowed = 3

    private struct Running {
        let hold: Hold
        let task: Task<Void, Never>
        let token: UUID
    }

    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private var running: [String: Running] = [:]

    public init(sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.sleep = sleep
        self.now = now
    }

    /// Presses at once, and keeps pressing every `interval` for `duration`. Nil, with nothing kept, when the first press is not taken:
    /// the phone cannot be kept awake this way, and the caller says why. `onEnd` is told when the hold ends on its own (the time is up,
    /// or the phone took no press three times in a row), not when it is stopped or replaced.
    public func start(_ id: String, every interval: Duration, for duration: Duration,
                      ping: @escaping @Sendable () async -> Bool,
                      onEnd: @escaping @Sendable () -> Void = {}) async -> Hold? {
        stop(id)
        guard await ping() else { return nil }
        let hold = Hold(until: now().addingTimeInterval(Double(duration.components.seconds)), interval: interval)
        let token = UUID()
        let (sleep, now) = (self.sleep, self.now)
        let task = Task { [weak self] in
            var misses = 0
            while !Task.isCancelled {
                do { try await sleep(interval) } catch { break }
                if Task.isCancelled || now() >= hold.until { break }
                if await ping() { misses = 0 } else {
                    misses += 1
                    if misses >= Self.missesAllowed { break }
                }
            }
            if !Task.isCancelled { onEnd() }
            await self?.finished(id, token: token)
        }
        running[id] = Running(hold: hold, task: task, token: token)
        return hold
    }

    /// Stops keeping a phone awake: it locks after its own delay again.
    public func stop(_ id: String) {
        running.removeValue(forKey: id)?.task.cancel()
    }

    public func hold(for id: String) -> Hold? { running[id]?.hold }

    /// Waits until the hold of `id` has ended by itself. For tests, which move their own clock.
    func settled(_ id: String) async {
        await running[id]?.task.value
    }

    private func finished(_ id: String, token: UUID) {
        if running[id]?.token == token { running.removeValue(forKey: id) }
    }
}
