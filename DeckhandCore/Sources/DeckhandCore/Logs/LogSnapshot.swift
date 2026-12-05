import Foundation

/// What a device logged lately, read once: for a reader that is not the log panel and has no stream of its own to keep.
public struct LogSnapshot: Sendable {
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?

    public init(runner: any ShellRunner = ProcessShellRunner(), locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.locateSDK = locateSDK
    }

    /// The last `limit` entries that pass `filter`, oldest first. `since` limits a simulator's log to that long ago;
    /// an Android device keeps a buffer of its own, so it answers with what that holds.
    public func read(_ device: Device, limit: Int, since: Duration, filter: LogFilter) async throws -> [LogEntry] {
        let entries: [LogEntry]
        switch (device.platform, device.isPhysical) {
        case (.android, _): entries = try await androidEntries(device)
        case (.ios, false): entries = try await simulatorEntries(device, since: since)
        case (.ios, true):
            throw LogSourceError.unsupported("Apple offers no log stream for a real iPhone or iPad outside Console.app")
        }
        let matcher = filter.compiled()
        return Array(entries.filter(matcher.matches).suffix(limit))
    }

    private func androidEntries(_ device: Device) async throws -> [LogEntry] {
        guard let sdk = locateSDK(), let serial = device.serial else {
            throw LogSourceError.unsupported("Android SDK not found — set path in Settings")
        }
        async let log = withDeadline(.seconds(20), "adb logcat") {
            try await runner.run(sdk.adbPath, ["-s", serial, "logcat", "-d", "-v", "threadtime", "-t", "6000"])
        }
        async let processes = try? await runner.run(sdk.adbPath, ["-s", serial, "shell", "ps", "-A", "-o", "PID,NAME"])
        let names = AndroidProcessNames.parse(await processes ?? "")
        return try await log.split(whereSeparator: \.isNewline).compactMap { line in
            guard var entry = LogParser.parseLogcat(String(line)) else { return nil }
            entry.deviceId = device.id
            entry.app = entry.pid.flatMap { names[$0] }
            return entry
        }
    }

    private func simulatorEntries(_ device: Device, since: Duration) async throws -> [LogEntry] {
        let seconds = max(1, Int(since / .seconds(1)))
        let output = try await withDeadline(.seconds(45), "simctl log show") {
            try await runner.run("/usr/bin/xcrun", ["simctl", "spawn", device.id, "log", "show", "--last", "\(seconds)s",
                                                      "--style", "ndjson", "--info", "--debug"])
        }
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            guard var entry = LogParser.parseApple(String(line)) else { return nil }
            entry.deviceId = device.id
            return entry
        }
    }
}
