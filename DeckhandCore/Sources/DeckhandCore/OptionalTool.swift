import Foundation

/// An open source program Deckhand can use when the user has installed it, and works without otherwise.
public enum OptionalTool: String, CaseIterable, Identifiable, Sendable {
    case scrcpy
    case baguette
    case bundletool
    case ffmpeg

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .scrcpy: "scrcpy"
        case .baguette: "Baguette"
        case .bundletool: "bundletool"
        case .ffmpeg: "ffmpeg"
        }
    }

    /// What the user gets by installing it.
    public var benefit: String {
        switch self {
        case .scrcpy: "A faster, sharper Android mirror with clipboard sync."
        case .baguette: "Touch and keyboard, rotation, the simulator camera and the foreground app for iOS simulators."
        case .bundletool: "Installing .aab app bundles on an Android device."
        case .ffmpeg: "Small MP4 recordings of an Android emulator, which records WebM files about twenty times bigger."
        }
    }

    public var homepage: URL {
        switch self {
        case .scrcpy: URL(string: "https://github.com/Genymobile/scrcpy")!
        case .baguette: URL(string: "https://github.com/tddworks/baguette")!
        case .bundletool: URL(string: "https://github.com/google/bundletool")!
        case .ffmpeg: URL(string: "https://ffmpeg.org")!
        }
    }

    public var brewFormula: String { rawValue }

    public var installCommand: String { "brew install \(brewFormula)" }

    public var upgradeCommand: String { "brew upgrade \(brewFormula)" }

    /// The oldest version that does what Deckhand asks of it, when one is known to fall short.
    public var minimumVersion: String? {
        switch self {
        case .baguette: "0.6.0"
        case .scrcpy, .bundletool, .ffmpeg: nil
        }
    }

    /// What makes the program say its version (they do not agree on how).
    var versionArguments: [String] {
        switch self {
        case .scrcpy, .baguette: ["--version"]
        case .bundletool: ["version"]
        case .ffmpeg: ["-version"]
        }
    }

    /// The variable that points Deckhand at a build of its own (a Baguette from a checkout, say).
    var environmentOverride: String? {
        switch self {
        case .baguette: "DECKHAND_BAGUETTE"
        case .bundletool: "BUNDLETOOL_PATH"
        case .scrcpy, .ffmpeg: nil
        }
    }

    public var customPathKey: String { "toolPath.\(rawValue)" }

    /// Where the user said the program is (Settings › Tools), when they did.
    public var customPath: String? {
        get {
            let path = UserDefaults.standard.string(forKey: customPathKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
        }
        nonmutating set {
            if let newValue, !newValue.isEmpty { UserDefaults.standard.set(newValue, forKey: customPathKey) }
            else { UserDefaults.standard.removeObject(forKey: customPathKey) }
        }
    }

    /// Where to look for the program, first the place it was pointed at, then Homebrew's two.
    public func candidates(custom: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var paths: [String] = []
        if let custom = custom ?? customPath { paths.append(custom) }
        if let key = environmentOverride, let path = environment[key], !path.isEmpty { paths.append(path) }
        return paths + ["/opt/homebrew/bin/\(rawValue)", "/usr/local/bin/\(rawValue)"]
    }

    public func locate(custom: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                       exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        candidates(custom: custom, environment: environment).first(where: exists)
    }
}

/// An action needed an `OptionalTool` that is not installed.
public struct MissingToolError: LocalizedError, Equatable, Sendable {
    public let tool: OptionalTool
    /// What could not be done, e.g. "Rotating a simulator".
    public let action: String

    public init(_ tool: OptionalTool, for action: String) {
        self.tool = tool
        self.action = action
    }

    public var errorDescription: String? {
        "\(action) needs \(tool.displayName), which is not installed. Run: \(tool.installCommand)"
    }
}
