import Foundation

public struct AndroidSDK: Sendable, Equatable {
    public let root: String
    public let emulatorPath: String
    public let adbPath: String

    public init(root: String) {
        self.root = root
        emulatorPath = root + "/emulator/emulator"
        adbPath = root + "/platform-tools/adb"
    }

    public var systemImagesPath: String { root + "/system-images" }

    /// Whether the emulator is there: an SDK of `platform-tools` alone drives phones and has no virtual devices.
    public var hasEmulator: Bool { FileManager.default.isExecutableFile(atPath: emulatorPath) }
}

extension AndroidSDK {
    /// What a person is told when no `adb` is found: what is looked for and where, because "set the path" says neither.
    public static let notFound = "Android SDK not found: Deckhand needs platform-tools/adb, looked for in the folder set in Settings › Android, "
        + "ANDROID_HOME, ANDROID_SDK_ROOT, ~/Library/Android/sdk, and as an adb on the PATH or in Homebrew's folders "
        + "(brew install --cask android-platform-tools). A phone needs no emulator."

    /// Where `avdmanager` may live, newest layout first.
    func avdManagerCandidates(listDirectory: (String) -> [String]) -> [String] {
        let versioned = listDirectory(root + "/cmdline-tools").sorted().reversed()
            .filter { $0 != "latest" }
            .map { root + "/cmdline-tools/\($0)/bin/avdmanager" }
        return [root + "/cmdline-tools/latest/bin/avdmanager"] + versioned + [root + "/tools/bin/avdmanager"]
    }
}

/// Finds the Android tools. What Deckhand needs is `platform-tools/adb`, which is all a phone asks for; the emulator is only for
/// virtual devices, so an SDK without one (`brew install --cask android-platform-tools`) is an SDK. A full SDK is not preferred to
/// the first that has adb: the order is the person's setting, the environment, Android Studio's folder, and then an `adb` on the PATH
/// or in Homebrew's folders.
public struct SDKLocator: Sendable {
    private let override: String?
    private let environment: [String: String]
    private let home: String
    private let isExecutable: @Sendable (String) -> Bool
    private let resolveLinks: @Sendable (String) -> String

    public init(override: String?,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                home: String = NSHomeDirectory(),
                isExecutable: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
                resolveLinks: @escaping @Sendable (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }) {
        self.override = override
        self.environment = environment
        self.home = home
        self.isExecutable = isExecutable
        self.resolveLinks = resolveLinks
    }

    public func locate() -> AndroidSDK? {
        candidates()
            .map(AndroidSDK.init(root:))
            .first { isExecutable($0.adbPath) }
    }

    private func candidates() -> [String] {
        let folders = [override.map(Self.root(ofChosen:)), environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"],
                       home + "/Library/Android/sdk"]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return folders + adbOnThePath()
    }

    /// A person may choose the `platform-tools` folder itself.
    static func root(ofChosen path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.hasSuffix("/platform-tools") ? String(trimmed.dropLast("/platform-tools".count)) : path
    }

    /// The SDK an `adb` of the PATH (or of Homebrew) belongs to: its link is followed to the `platform-tools` it lives in.
    private func adbOnThePath() -> [String] {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let folders = path + ["/opt/homebrew/bin", "/usr/local/bin"]
        var roots: [String] = []
        for folder in folders {
            let adb = folder + "/adb"
            guard isExecutable(adb) else { continue }
            let real = resolveLinks(adb)
            guard real.hasSuffix("/platform-tools/adb") else { continue }
            let root = String(real.dropLast("/platform-tools/adb".count))
            if !roots.contains(root) { roots.append(root) }
        }
        return roots
    }
}
