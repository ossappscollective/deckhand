import CryptoKit
import Foundation

public enum IOSShareAppError: LocalizedError, Equatable, Sendable {
    case notBuilt
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notBuilt: "This build of Deckhand has no share app for iOS simulators. DeckhandShareIOS/build.sh makes it."
        case .failed(let reason): reason
        }
    }
}

/// The app that gives an iOS simulator Deckhand in its share sheet and in the Files app: a Share extension that sends what is shared
/// to the Mac, and a File Provider extension that shows the Mac's shared folders. Deckhand carries it zipped, installs it with
/// `simctl install` and starts it once with `--register`, which takes away the Files place of the first versions. Both extensions talk to Deckhand
/// through a unix socket (a simulator shares the Mac's filesystem), so nothing else is set up.
public struct IOSShareApp: Sendable {
    public static let bundleId = "com.deckhand.share"

    private let runner: any ShellRunner
    private let bundled: @Sendable () -> String?
    private let supportDirectory: String
    private let statePath: String

    public init(runner: any ShellRunner = ProcessShellRunner(), bundled: @escaping @Sendable () -> String? = { nil },
                supportDirectory: String = NSHomeDirectory() + "/Library/Application Support/Deckhand/IOSShare") {
        self.runner = runner
        self.bundled = bundled
        self.supportDirectory = supportDirectory
        statePath = supportDirectory + "/installed.json"
    }

    public var isAvailable: Bool { bundled().map { FileManager.default.isReadableFile(atPath: $0) } ?? false }

    /// Puts the app on the simulator when it is not there or is an older build, and starts it once to add the Files place.
    public func install(on udid: String) async throws {
        guard let archive = bundled(), FileManager.default.isReadableFile(atPath: archive) else { throw IOSShareAppError.notBuilt }
        let version: String
        do {
            version = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: archive))).prefix(5)
                .map { String(format: "%02x", $0) }.joined()
        } catch {
            throw IOSShareAppError.failed("The share app could not be read: \(error.localizedDescription)")
        }
        var state = loadState()
        // an erased simulator lost the app whatever was written down
        let present = (try? await runner.run("/usr/bin/xcrun", ["simctl", "get_app_container", udid, Self.bundleId])) != nil
        if present, state[udid] == version { return }

        let directory = "\(supportDirectory)/\(version)"
        let app = directory + "/DeckhandShare.app"
        if !FileManager.default.fileExists(atPath: app) {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            do {
                _ = try await runner.run("/usr/bin/ditto", ["-x", "-k", archive, directory])
            } catch {
                throw IOSShareAppError.failed("The share app could not be unpacked")
            }
        }
        _ = try await runner.run("/usr/bin/xcrun", ["simctl", "install", udid, app])
        // adds Deckhand to the Files app; the app ends itself once it has
        _ = try? await runner.run("/usr/bin/xcrun", ["simctl", "launch", udid, Self.bundleId, "--register"])
        state[udid] = version
        saveState(state)
    }

    private func loadState() -> [String: String] {
        guard let data = FileManager.default.contents(atPath: statePath) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func saveState(_ state: [String: String]) {
        try? FileManager.default.createDirectory(atPath: supportDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(state).write(to: URL(fileURLWithPath: statePath), options: .atomic)
    }
}
