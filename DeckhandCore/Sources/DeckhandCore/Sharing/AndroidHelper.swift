import Foundation

/// The small app (`com.deckhand.helper`) that Deckhand keeps on Android devices: it routes traffic to the proxy, is a share target
/// that sends what you share to the Mac, and shows the Mac's folders in the file picker.
public struct AndroidHelper: Sendable {
    public static let package = "com.deckhand.helper"
    /// `versionCode` of the bundled helper: a device with an older one gets the new build.
    public static let version = 4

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
}
