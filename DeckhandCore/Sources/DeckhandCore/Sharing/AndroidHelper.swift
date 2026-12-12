import Foundation

/// The small app (`com.deckhand.helper`) that Deckhand keeps on Android devices: it routes traffic to the proxy, is a share target
/// that sends what you share to the Mac, and shows the Mac's folders in the file picker.
public struct AndroidHelper: Sendable {
    public static let package = "com.deckhand.helper"
    /// `versionCode` of the bundled helper: a device with an older one gets the new build.
    public static let version = 5

    private let runner: any ShellRunner
    private let adbPath: String
    private let apk: String

    public init(runner: any ShellRunner, adbPath: String, apk: String) {
        self.runner = runner
        self.adbPath = adbPath
        self.apk = apk
    }

    private func adb(_ serial: String, _ arguments: [String]) async throws -> String {
        try await runner.run(adbPath, ["-s", serial] + arguments)
    }

    /// Installs the helper, or replaces an older one.
    public func installIfNeeded(serial: String) async throws {
        let installed = (try? await adb(serial, ["shell", "dumpsys", "package", Self.package])) ?? ""
        if let range = installed.range(of: #"versionCode=(\d+)"#, options: .regularExpression),
           let version = Int(installed[range].dropFirst("versionCode=".count)), version >= Self.version { return }
        do {
            _ = try await adb(serial, ["install", "-r", "-g", apk])
        } catch {
            // an APK signed with another key (a build from another machine) cannot replace the installed one
            _ = try? await adb(serial, ["uninstall", Self.package])
            _ = try await adb(serial, ["install", "-g", apk])
        }
    }

    /// The shell command that moves an emulator with the helper, which is the only way to give it a bearing (its console takes
    /// none, so a navigation app would face north all the time). Android lets only the mock location app do it: adb makes the
    /// helper that app first, which fails when the helper is not installed.
    static func locationCommand(for sample: LocationSample) -> String {
        var extras = ["--ed latitude \(Geo.format(sample.point.latitude))", "--ed longitude \(Geo.format(sample.point.longitude))"]
        if let elevation = sample.point.elevation { extras.append("--ed altitude \(Geo.format(elevation, digits: 1))") }
        if let speed = sample.speed { extras.append("--ed speed \(Geo.format(speed, digits: 2))") }
        if let bearing = sample.bearing { extras.append("--ed bearing \(Geo.format(bearing, digits: 1))") }
        return locationBroadcast(action: "SET_LOCATION", extras: extras)
    }

    /// Gives the position back to the emulator.
    static let clearLocationCommand = locationBroadcast(action: "CLEAR_LOCATION", extras: [])

    private static func locationBroadcast(action: String, extras: [String]) -> String {
        let broadcast = (["am broadcast --receiver-foreground -n \(package)/.LocationReceiver -a \(package).\(action)"] + extras).joined(separator: " ")
        return "appops set \(package) android:mock_location allow; \(broadcast)"
    }

    /// Whether what `am broadcast` printed says the helper took the position (the receiver answers with a result of 1).
    static func tookLocation(_ output: String) -> Bool { output.contains("result=1") }
}

/// Which emulators have a helper that can move them: asked again after a while, since the helper may be installed later.
public final class HelperLocationState: @unchecked Sendable {
    public static let shared = HelperLocationState()

    private let retryAfter: TimeInterval
    private let lock = NSLock()
    private var failedAt: [String: Date] = [:]

    public init(retryAfter: TimeInterval = 30) {
        self.retryAfter = retryAfter
    }

    func shouldTry(_ serial: String, now: Date = Date()) -> Bool {
        lock.withLock { failedAt[serial].map { now.timeIntervalSince($0) >= retryAfter } ?? true }
    }

    func record(_ serial: String, worked: Bool, now: Date = Date()) {
        lock.withLock { failedAt[serial] = worked ? nil : now }
    }
}
