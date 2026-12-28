import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct InstalledApp: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isSystem: Bool

    public init(id: String, name: String, isSystem: Bool) {
        self.id = id
        self.name = name
        self.isSystem = isSystem
    }

    /// By the name a person reads, then by id.
    static func isOrdered(_ first: InstalledApp, before second: InstalledApp) -> Bool {
        switch first.name.localizedCaseInsensitiveCompare(second.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: first.id < second.id
        }
    }

    /// Whether `filter` is in the name or in the id, whatever the case.
    public func matches(_ filter: String) -> Bool {
        filter.isEmpty || name.localizedCaseInsensitiveContains(filter) || id.localizedCaseInsensitiveContains(filter)
    }
}

enum ExtractedApp {
    /// `name` with `pathExtension` in `directory`, or with ` 2`, ` 3` before the extension when something is there: an earlier
    /// copy is not overwritten. The extension is given because a package name has dots of its own.
    static func freePath(in directory: String, name: String, pathExtension: String = "") -> String {
        let manager = FileManager.default
        let suffix = pathExtension.isEmpty ? "" : "." + pathExtension
        var candidate = "\(directory)/\(name)\(suffix)"
        var number = 2
        while manager.fileExists(atPath: candidate) {
            candidate = "\(directory)/\(name) \(number)\(suffix)"
            number += 1
        }
        return candidate
    }
}

/// One-off actions on a running device. Nothing here runs until the user picks it.
public enum DeviceTool: Sendable, Equatable {
    case screenshot
    case startRecording
    case stopRecording
    case appearance(dark: Bool)
    /// Switches to the other of dark and light, whichever the device is in.
    case toggleAppearance
    /// One step up or down in the system text size.
    case textSize(larger: Bool)
    case openURL(String)
    /// Android: hands text, a file or several files to an app as if they had been shared to it (`ACTION_SEND`, or
    /// `ACTION_SEND_MULTIPLE` for several), to the app of this package or, with none, to the one the system asks the person to pick.
    case share(ShareContent, app: String?)
    /// A local `.app` / `.apk` / `.tar.gz` / `.zip`, or an http(s) URL to one.
    case install(String)
    case location(latitude: Double, longitude: Double)
    case clearLocation
    case statusBar(clean: Bool)
    case rotate
    case rotateLeft
    case animations(enabled: Bool)
    /// Makes the on-screen keyboard appear when a field takes the focus (`show`), or leaves it to the device as it was.
    case softKeyboard(show: Bool)
    /// Switches an accessibility setting of a simulator or an Android device (see `AccessibilityOption`).
    case accessibility(AccessibilityOption, enabled: Bool)
    case showTaps(enabled: Bool)
    /// iPhone: keeps the phone from locking (a press of Shift at an interval) for `minutes`, or for as long as the setting says, or lets it lock again.
    case keepAwake(enabled: Bool, minutes: Int?)
    case reboot
    case shell
    /// Opens scrcpy (if installed) for a full-speed mirror in its own window.
    case scrcpy
    case logs
    case revealStorage
    /// Android: copies a file or folder to the device's Download folder.
    case pushFile(String)
    /// Simulator: copies a file or folder into the Files app ("On My iPhone").
    case copyToFiles(String)
    /// Simulator: adds a photo or video to the library.
    case addMedia(String)
    case launch(app: String)
    /// Simulator: quits the app if it runs and starts it again (needed to pick up an injected virtual camera).
    case relaunch(app: String)
    case stopApp(app: String)
    case uninstall(app: String)
    case clearData(app: String)
    case revealAppData(app: String)
    /// Simulator and Android: copies the app's `.app` or `.apk` (with its splits, in a folder) into a folder on this Mac.
    case extractApp(app: String, to: String)

    /// What a progress over the device says while this runs; nil for what is over at once.
    public var activityTitle: String? {
        func name(_ source: String) -> String {
            URL(string: source).flatMap { $0.scheme?.hasPrefix("http") == true ? $0.lastPathComponent : nil }
                ?? (source as NSString).lastPathComponent
        }
        switch self {
        case .install(let source): return "Installing \(name(source))"
        case .pushFile(let path), .copyToFiles(let path): return "Copying \(name(path))"
        case .addMedia(let path): return "Adding \(name(path))"
        case .share(.file(let path), _): return "Sharing \(name(path))"
        case .share(.files(let paths), _): return "Sharing \(paths.count) files"
        default: return nil
        }
    }

    /// Whether the build this tool installs is one the device takes: an `.apk` for Android, an `.app` or `.tar.gz` for a
    /// simulator, an `.ipa` for an iPhone. True for every other tool. It is what lets one install go to several devices
    /// and skip the ones it does not fit, instead of failing on them.
    public func fits(_ device: Device) -> Bool {
        guard case .install(let source) = self else { return true }
        let path = URL(string: source).flatMap { $0.scheme?.hasPrefix("http") == true ? $0.path : nil } ?? source
        return FileDrop.action(for: path, on: device) == .install
    }

    /// Physical devices lack the emulator console and most simulator-only switches.
    public func isSupported(for device: Device) -> Bool {
        if case .accessibility(let option, _) = self { return option.isSupported(for: device) }
        guard device.isPhysical else { return isSupported(on: device.platform) }
        switch (device.platform, self) {
        case (.ios, .screenshot), (.ios, .startRecording), (.ios, .stopRecording), (.ios, .install),
             (.ios, .launch), (.ios, .uninstall), (.ios, .stopApp), (.ios, .appearance), (.ios, .openURL), (.ios, .location),
             (.ios, .clearLocation), (.ios, .reboot), (.ios, .keepAwake): return true
        case (.ios, _): return false
        case (.android, .location), (.android, .revealStorage): return false
        case (.android, _): return isSupported(on: .android)
        }
    }

    public func isSupported(on platform: Platform) -> Bool {
        switch self {
        case .accessibility(let option, _): option.isSupported(on: platform)
        case .clearLocation, .statusBar, .revealAppData, .addMedia, .copyToFiles, .relaunch: platform == .ios
        case .animations, .scrcpy, .pushFile, .share: platform == .android
        case .keepAwake: false
        default: true
        }
    }
}

/// What is shared to an app.
public enum ShareContent: Sendable, Equatable {
    case text(String)
    /// A file on this Mac: an image, a video, a PDF, anything an app takes in.
    case file(String)
    /// Several files, handed over in one share the way a gallery shares a selection.
    case files([String])

    var kind: String {
        switch self {
        case .text: "text"
        case .file: "file"
        case .files(let paths): paths.count == 1 ? "file" : "\(paths.count) files"
        }
    }
}

/// How a simulator is held. Phones do not turn upside down, so a turn from a landscape goes back to portrait.
public enum SimulatorOrientation: String, Sendable, Equatable {
    case portrait
    case landscapeLeft = "landscape-left"
    case landscapeRight = "landscape-right"

    public func turned(clockwise: Bool) -> SimulatorOrientation {
        self == .portrait ? (clockwise ? .landscapeRight : .landscapeLeft) : .portrait
    }
}

/// What dropping a file on a device does.
public enum FileDropAction: Equatable, Sendable {
    case install
    /// Android: into the Download folder.
    case push
    /// Simulator: into the Files app.
    case copyToFiles
    case addMedia
    case unsupported(String)
}

public enum FileDrop {
    private static let media: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "tif", "tiff", "bmp", "webp",
                                             "mov", "mp4", "m4v"]

    public static func action(for path: String, on device: Device) -> FileDropAction {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        let archive = name.hasSuffix(".tar.gz") || ext == "tgz" || ext == "zip"
        switch device.platform {
        case .android:
            return ["apk", "apkm", "xapk", "aab", "apks"].contains(ext) ? .install : .push
        case .ios where device.isPhysical:
            return ext == "ipa" || ext == "app" || archive ? .install : .unsupported("Only .ipa and .app files can be dropped on an iPhone or iPad")
        case .ios:
            if ext == "app" || ext == "ipa" || archive { return .install }
            return media.contains(ext) ? .addMedia : .copyToFiles
        }
    }
}

struct CaptureNamer: Sendable {
    let now: @Sendable () -> Date
    let prepareDirectory: @Sendable (String) -> Void

    static let live = CaptureNamer(now: Date.init) {
        try? FileManager.default.createDirectory(atPath: $0, withIntermediateDirectories: true)
    }

    func path(in directory: String, device: Device, fileExtension: String) -> String {
        prepareDirectory(directory)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let safeName = device.name.map { $0.isLetter || $0.isNumber || $0 == "-" ? String($0) : "_" }.joined()
        return "\(directory)/\(safeName)-\(formatter.string(from: now())).\(fileExtension)"
    }
}

enum TerminalLauncher {
    /// Runs `commandLine` in a new window of `terminal` through an executable `.command` file, which needs no
    /// Automation permission.
    static func open(_ commandLine: String, in terminal: TerminalApp = .terminal, runner: any ShellRunner,
                     directory: String = NSTemporaryDirectory()) async throws {
        let path = "\(directory)/deckhand-\(UUID().uuidString).command"
        let script = "#!/bin/zsh\nclear\nrm -f \"$0\"\n\(commandLine)\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try await runner.run("/usr/bin/open", terminal.openArguments(script: path))
    }

    static func quote(_ value: String) -> String { RemoteShell.quote(value) }
}

/// Turns a user-supplied source (path or URL) into something `simctl install` / `adb install` accepts.
struct AppPackageResolver: Sendable {
    let runner: any ShellRunner
    let fileExtension: String
    /// Extensions usable as they are; anything else is treated as an archive to unpack.
    let acceptedExtensions: Set<String>
    let temporaryDirectory: String

    init(runner: any ShellRunner, fileExtension: String, acceptedExtensions: Set<String>? = nil,
         temporaryDirectory: String = NSTemporaryDirectory()) {
        self.runner = runner
        self.fileExtension = fileExtension
        self.acceptedExtensions = acceptedExtensions ?? [fileExtension]
        self.temporaryDirectory = temporaryDirectory
    }

    func resolve(_ source: String) async throws -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let workDirectory = "\(temporaryDirectory)/Deckhand-\(UUID().uuidString)"
        let local: String
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            try FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
            let name = URL(string: trimmed)?.lastPathComponent ?? ""
            local = "\(workDirectory)/\(name.isEmpty || name == "/" ? "download" : name)"
            try await runner.run("/usr/bin/curl", ["-fL", "--silent", "--show-error", "-o", local, trimmed])
        } else {
            local = (trimmed as NSString).expandingTildeInPath
        }
        if acceptedExtensions.contains(URL(fileURLWithPath: local).pathExtension.lowercased()) { return local }
        return try await extract(local, into: workDirectory)
    }

    private func extract(_ archive: String, into workDirectory: String) async throws -> String {
        try FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        let unpacked = "\(workDirectory)/unpacked"
        try FileManager.default.createDirectory(atPath: unpacked, withIntermediateDirectories: true)
        switch Self.archiveKind(archive) {
        case .gzip: try await runner.run("/usr/bin/tar", ["-xzf", archive, "-C", unpacked])
        case .zip: try await runner.run("/usr/bin/unzip", ["-q", archive, "-d", unpacked])
        case .unknown:
            throw ShellError(command: "install", exitCode: 1,
                             stderr: "Expected a .\(fileExtension) file or a .tar.gz / .zip containing one")
        }
        guard let found = Self.firstMatch(in: unpacked, fileExtension: fileExtension) else {
            throw ShellError(command: "install", exitCode: 1, stderr: "No .\(fileExtension) found in the archive")
        }
        return found
    }

    enum ArchiveKind { case gzip, zip, unknown }

    static func archiveKind(_ path: String) -> ArchiveKind {
        guard let handle = FileHandle(forReadingAtPath: path) else { return .unknown }
        defer { try? handle.close() }
        let magic = [UInt8](handle.readData(ofLength: 2))
        if magic == [0x1f, 0x8b] { return .gzip }
        if magic == [0x50, 0x4b] { return .zip }
        return .unknown
    }

    static func firstMatch(in directory: String, fileExtension: String) -> String? {
        guard let enumerator = FileManager.default.enumerator(atPath: directory) else { return nil }
        for case let relative as String in enumerator where relative.hasSuffix(".\(fileExtension)") {
            if fileExtension == "app" { enumerator.skipDescendants() }
            return "\(directory)/\(relative)"
        }
        return nil
    }
}

public struct SimulatorTools: Sendable {
    /// Where `openLogs` runs.
    public var terminal: TerminalApp = .terminal
    private let runner: any ShellRunner
    private let namer: CaptureNamer
    private let temporaryDirectory: String
    private let xcrun = "/usr/bin/xcrun"
    private let locateBaguette: @Sendable () -> String?
    /// Connects or disconnects the hardware keyboard of a simulator (by its identifier); what went wrong, or nil.
    var connectHardwareKeyboard: @Sendable (String, Bool) -> String? = { SimulatorKeyboard.connectHardwareKeyboard($1, udid: $0) }

    public init(runner: any ShellRunner) {
        self.init(runner: runner, namer: .live, temporaryDirectory: NSTemporaryDirectory())
    }

    init(runner: any ShellRunner, namer: CaptureNamer, temporaryDirectory: String,
         locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() }) {
        self.runner = runner
        self.namer = namer
        self.temporaryDirectory = temporaryDirectory
        self.locateBaguette = locateBaguette
    }

    /// Turns the simulator's screen. Apple offers no command for it (Simulator.app does it through a private
    /// interface), so this goes through Baguette.
    public func setOrientation(_ device: Device, _ orientation: SimulatorOrientation) async throws {
        guard let baguette = locateBaguette() else {
            throw MissingToolError(.baguette, for: "Rotating a simulator")
        }
        try await runner.run(baguette, ["orientation", "--udid", device.id, orientation.rawValue])
    }

    public func screenshot(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "png")
        try await simctl(["io", device.id, "screenshot", "--type=png", path])
        return path
    }

    public func startRecording(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "mov")
        try await runner.launchDetached(xcrun, ["simctl", "io", device.id, "recordVideo", "--codec=h264", "--force", path],
                                        failureWindow: .seconds(1))
        return path
    }

    public func stopRecording(_ device: Device) async throws {
        try await runner.run("/usr/bin/pkill", ["-INT", "-f", "simctl io \(device.id) recordVideo"])
    }

    public func setAppearance(_ device: Device, dark: Bool) async throws {
        try await simctl(["ui", device.id, "appearance", dark ? "dark" : "light"])
    }

    /// Returns whether the simulator is dark afterwards.
    public func toggleAppearance(_ device: Device) async throws -> Bool {
        let current = try await simctl(["ui", device.id, "appearance"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dark = current != "dark"
        try await setAppearance(device, dark: dark)
        return dark
    }

    public func changeTextSize(_ device: Device, larger: Bool) async throws {
        try await simctl(["ui", device.id, "content_size", larger ? "increment" : "decrement"])
    }

    /// Writes the preference (or asks `simctl ui` for increased contrast). Apps that are running keep what they read when they
    /// started: they see it after they are started again.
    public func setAccessibility(_ device: Device, _ option: AccessibilityOption, enabled: Bool) async throws {
        if option == .increaseContrast {
            try await simctl(["ui", device.id, "increase_contrast", enabled ? "enabled" : "disabled"])
        } else if let key = option.simulatorKey {
            try await simctl(["spawn", device.id, "defaults", "write", "com.apple.Accessibility", key, "-bool", enabled ? "true" : "false"])
        } else {
            throw MCPToolError("\(option.title) is not a setting of an iOS simulator.")
        }
    }

    /// Without a hardware keyboard connected, a simulator draws its own keyboard; with one it draws none.
    public func setSoftKeyboard(_ device: Device, show: Bool) throws {
        if let problem = connectHardwareKeyboard(device.id, !show) { throw MCPToolError(problem) }
    }

    public func accessibility(_ device: Device) async -> Set<AccessibilityOption> {
        // a domain that was never written is not there to read
        let defaults = (try? await simctl(["spawn", device.id, "defaults", "read", "com.apple.Accessibility"])) ?? ""
        let contrast = (try? await simctl(["ui", device.id, "increase_contrast"]))?.trimmingCharacters(in: .whitespacesAndNewlines) == "enabled"
        return AccessibilityState.simulator(defaults: defaults, increasedContrast: contrast)
    }

    /// One JPEG frame of the screen, for the polling mirror.
    public func captureFrame(_ device: Device) async throws -> Data {
        let path = "\(temporaryDirectory)/deckhand-frame-\(device.id).jpg"
        defer { try? FileManager.default.removeItem(atPath: path) }
        // a simulator that has just shut down leaves `simctl io` waiting for ever
        _ = try await withDeadline(.seconds(5), "simctl io screenshot") { try await simctl(["io", device.id, "screenshot", "--type=jpeg", path]) }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// Whether the screen is held in landscape, told by the shape of a screenshot: a simulator cannot be asked how it is held, and
    /// it may have been turned elsewhere (in Simulator.app, or before Deckhand started).
    public func isLandscape(_ device: Device) async throws -> Bool {
        let data = try await captureFrame(device)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw CocoaError(.fileReadCorruptFile) }
        return width > height
    }

    public func openURL(_ device: Device, _ url: String) async throws {
        try await simctl(["openurl", device.id, url])
    }

    /// Copies a file or folder to where the Files app lists "On My iPhone", and returns that folder.
    @discardableResult
    public func copyToFiles(_ device: Device, path: String) async throws -> String {
        let apps = try await simctl(["listapps", device.id])
        guard let storage = SimctlParser.fileProviderStorage(listApps: apps) else {
            throw ShellError(command: "simctl", exitCode: 1,
                             stderr: "The Files app storage was not found. Open the Files app on the simulator once and try again.")
        }
        try await runner.run("/bin/mkdir", ["-p", storage])
        try await runner.run("/bin/cp", ["-R", path, storage + "/"])
        return storage
    }

    public func addMedia(_ device: Device, path: String) async throws {
        try await simctl(["addmedia", device.id, path])
    }

    public func pasteboard(_ device: Device) async throws -> String {
        try await simctl(["pbpaste", device.id])
    }

    /// Copies the Mac clipboard onto the simulator.
    public func pushHostPasteboard(_ device: Device) async throws {
        try await simctl(["pbsync", "host", device.id])
    }

    /// Copies the simulator clipboard onto the Mac.
    public func pullPasteboard(_ device: Device) async throws {
        try await simctl(["pbsync", device.id, "host"])
    }

    public func install(_ device: Device, source: String) async throws {
        let app = try await AppPackageResolver(runner: runner, fileExtension: "app",
                                               temporaryDirectory: temporaryDirectory).resolve(source)
        try await simctl(["install", device.id, app])
    }

    public func listApps(_ device: Device, includeSystem: Bool) async throws -> [InstalledApp] {
        let apps = SimctlParser.parseApps(try await simctl(["listapps", device.id]))
        return includeSystem ? apps : apps.filter { !$0.isSystem }
    }

    public func launch(_ device: Device, app: String) async throws {
        try await simctl(["launch", device.id, app])
    }

    public func relaunch(_ device: Device, app: String) async throws {
        try await simctl(["launch", "--terminate-running-process", device.id, app])
    }

    public func terminate(_ device: Device, app: String) async throws {
        try await simctl(["terminate", device.id, app])
    }

    public func uninstall(_ device: Device, app: String) async throws {
        try await simctl(["uninstall", device.id, app])
    }

    /// Copies the `.app` of an installed app to `directory`, which `install` takes again on another simulator. It is a build for the
    /// simulator: an iPhone does not take it.
    public func extractApp(_ device: Device, app: String, to directory: String) async throws -> String {
        let bundle = try await simctl(["get_app_container", device.id, app, "app"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = ExtractedApp.freePath(in: directory, name: ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension, pathExtension: (bundle as NSString).pathExtension)
        try await runner.run("/usr/bin/ditto", [bundle, destination])
        return destination
    }

    public func revealAppData(_ device: Device, app: String) async throws {
        let path = try await simctl(["get_app_container", device.id, app, "data"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await runner.run("/usr/bin/open", [path])
    }

    /// Quits the app and empties its data folder (Documents, Library, tmp), which is what Android's clear data does. What the
    /// system keeps for the app outside it (the keychain, its app group) stays.
    public func clearData(_ device: Device, app: String) async throws {
        _ = try? await simctl(["terminate", device.id, app])
        let path = try await simctl(["get_app_container", device.id, app, "data"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // the folder of a simulator's app, and nothing else, is emptied
        guard path.contains("/Data/Application/") else { throw ShellError(command: "clear data", exitCode: 1, stderr: "\(app) has no data folder") }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where !name.hasPrefix(".com.apple.mobile_container_manager") {
            try FileManager.default.removeItem(atPath: "\(path)/\(name)")
        }
    }

    /// Shuts the simulator down and boots it again.
    public func reboot(_ device: Device) async throws {
        _ = try? await simctl(["shutdown", device.id])
        try await simctl(["boot", device.id])
        try await simctl(["bootstatus", device.id])
    }

    public func setLocation(_ device: Device, latitude: Double, longitude: Double) async throws {
        try await simctl(["location", device.id, "set", "\(Geo.format(latitude)),\(Geo.format(longitude))"])
    }

    public func clearLocation(_ device: Device) async throws {
        try await simctl(["location", device.id, "clear"])
    }

    public func setCleanStatusBar(_ device: Device, clean: Bool) async throws {
        if clean {
            try await simctl(["status_bar", device.id, "override", "--time", "9:41", "--batteryState", "charged",
                              "--batteryLevel", "100", "--cellularBars", "4", "--wifiBars", "3"])
        } else {
            try await simctl(["status_bar", device.id, "clear"])
        }
    }

    public func openLogs(_ device: Device) async throws {
        try await TerminalLauncher.open("xcrun simctl spawn \(device.id) log stream --level debug", in: terminal, runner: runner)
    }

    public func revealStorage(_ device: Device) async throws {
        try await runner.run("/usr/bin/open", ["\(NSHomeDirectory())/Library/Developer/CoreSimulator/Devices/\(device.id)"])
    }

    @discardableResult
    private func simctl(_ arguments: [String]) async throws -> String {
        try await runner.run(xcrun, ["simctl"] + arguments)
    }
}

public struct EmulatorTools: Sendable {
    /// Where `openShell` and `openLogs` run.
    public var terminal: TerminalApp = .terminal
    /// Reads the names of the apps; without it the package names stand for them.
    public var appLabels: AndroidAppLabels?
    /// The helper app's APK, which shares several files at once (`am start` cannot carry a list of files).
    public var helperAPK: @Sendable () -> String? = { nil }
    private let runner: any ShellRunner
    private let sdk: AndroidSDK
    private let avdHome: String
    private let namer: CaptureNamer
    private let temporaryDirectory: String
    private let locateBundletool: @Sendable () -> String?
    /// How long a phone's recorder is given to finish its file when it is stopped.
    var phoneRecordingSettle: Duration = .seconds(1.5)

    public init(runner: any ShellRunner, sdk: AndroidSDK, avdHome: String = NSHomeDirectory() + "/.android/avd") {
        self.init(runner: runner, sdk: sdk, avdHome: avdHome, namer: .live, temporaryDirectory: NSTemporaryDirectory())
    }

    init(runner: any ShellRunner, sdk: AndroidSDK, avdHome: String, namer: CaptureNamer, temporaryDirectory: String,
         locateBundletool: @escaping @Sendable () -> String? = EmulatorTools.defaultBundletool) {
        self.runner = runner
        self.sdk = sdk
        self.avdHome = avdHome
        self.namer = namer
        self.temporaryDirectory = temporaryDirectory
        self.locateBundletool = locateBundletool
    }

    static let defaultBundletool: @Sendable () -> String? = {
        OptionalTool.bundletool.locate()
    }

    private static let remoteScreenshot = "/sdcard/deckhand-screenshot.png"

    public func screenshot(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "png")
        try await adb(device, ["shell", "screencap", "-p", Self.remoteScreenshot])
        defer { Task { _ = try? await adb(device, ["shell", "rm", Self.remoteScreenshot]) } }
        try await adb(device, ["pull", Self.remoteScreenshot, path])
        return path
    }

    public func startRecording(_ device: Device, directory: String) async throws -> String {
        if device.isPhysical { return try await startPhoneRecording(device, directory: directory) }
        let path = namer.path(in: directory, device: device, fileExtension: "webm")
        try await adb(device, ["emu", "screenrecord", "start", "--time-limit", "600", path])
        return path
    }

    public func stopRecording(_ device: Device) async throws {
        try await adb(device, ["emu", "screenrecord", "stop"])
    }

    // MARK: A phone's own recorder

    /// `screenrecord` runs on the phone and writes an H.264 MP4 there, small and with nothing to convert, but it stops after three
    /// minutes. A loop on the phone starts the next file when one is full, until the flag file that keeps it going is removed.
    static func recordingTag(for device: Device) -> String {
        "deckhand-rec-" + (device.serial ?? device.id).map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
    }

    static let phoneBitRate = 8_000_000

    private func startPhoneRecording(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "mp4")
        let tag = Self.recordingTag(for: device)
        // an earlier recording that was never stopped: its files and its loop are gone before this one starts
        _ = try? await adb(device, ["shell", "rm -f /sdcard/\(tag).run /sdcard/\(tag)-*.mp4; pkill -INT screenrecord"])
        // `$i` is for the phone's shell; a file that cannot be written (a screen that cannot be recorded) ends the loop
        let loop = "touch /sdcard/\(tag).run; i=0; while [ -e /sdcard/\(tag).run ]; do "
            + "screenrecord --bit-rate \(Self.phoneBitRate) --time-limit 180 /sdcard/\(tag)-$i.mp4 || break; i=$((i+1)); done"
        try await runner.launchDetached(sdk.adbPath, ["-s", try serial(of: device), "shell", loop], failureWindow: .seconds(2))
        return path
    }

    /// Ends the recording of a phone and brings the files to the Mac: the one file at `path`, or `path` with `-1`, `-2` for what is
    /// longer than three minutes. Says which files there are.
    public func stopPhoneRecording(_ device: Device, saving path: String) async throws -> [String] {
        let tag = Self.recordingTag(for: device)
        // the flag first, so that the loop does not start another file when this one ends; then the file being written is ended
        // properly (SIGINT), which writes its index
        _ = try await adb(device, ["shell", "rm -f /sdcard/\(tag).run; pkill -INT screenrecord"])
        try await Task.sleep(for: phoneRecordingSettle)
        let listing = (try? await adb(device, ["shell", "ls /sdcard/\(tag)-*.mp4"])) ?? ""
        let remote = listing.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("/sdcard/\(tag)-") && $0.hasSuffix(".mp4") }
            .sorted { Self.index(of: $0) < Self.index(of: $1) }
        guard !remote.isEmpty else {
            throw ShellError(command: "screenrecord", exitCode: 1, stderr: "The phone recorded nothing. A screen that apps protect (a banking app, a video with DRM) cannot be recorded.")
        }
        var saved: [String] = []
        let base = (path as NSString).deletingPathExtension
        for (offset, file) in remote.enumerated() {
            let destination = remote.count == 1 ? path : "\(base)-\(offset + 1).mp4"
            try await adb(device, ["pull", file, destination])
            saved.append(destination)
        }
        _ = try? await adb(device, ["shell", "rm -f " + remote.joined(separator: " ")])
        return saved
    }

    static func index(of remoteFile: String) -> Int {
        guard let match = remoteFile.firstMatch(of: /-(\d+)\.mp4$/) else { return 0 }
        return Int(match.1) ?? 0
    }

    public func setAppearance(_ device: Device, dark: Bool) async throws {
        try await adb(device, ["shell", "cmd", "uimode", "night", dark ? "yes" : "no"])
    }

    /// Returns whether the device is dark afterwards.
    public func toggleAppearance(_ device: Device) async throws -> Bool {
        let current = try await adb(device, ["shell", "cmd", "uimode", "night"])
        let dark = !current.lowercased().contains("yes")
        try await setAppearance(device, dark: dark)
        return dark
    }

    static let fontScales: [Double] = [0.85, 1.0, 1.15, 1.3]

    /// Steps `font_scale` through the sizes Android's own setting offers.
    public func changeTextSize(_ device: Device, larger: Bool) async throws {
        let current = Double(try await adb(device, ["shell", "settings", "get", "system", "font_scale"])
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1.0
        let index = Self.fontScales.enumerated().min { abs($0.element - current) < abs($1.element - current) }?.offset ?? 1
        let next = Self.fontScales[min(max(index + (larger ? 1 : -1), 0), Self.fontScales.count - 1)]
        try await adb(device, ["shell", "settings", "put", "system", "font_scale", String(next)])
    }

    public func setAccessibility(_ device: Device, _ option: AccessibilityOption, enabled: Bool) async throws {
        func put(_ key: String, _ value: String) async throws { try await adb(device, ["shell", "settings", "put", "secure", key, value]) }
        switch option {
        case .reduceMotion: try await setAnimations(device, enabled: !enabled)
        case .increaseContrast: try await put("high_text_contrast_enabled", enabled ? "1" : "0")
        case .invertColors: try await put("accessibility_display_inversion_enabled", enabled ? "1" : "0")
        case .grayscale:
            // the color correction setting, in its monochromacy mode
            if enabled { try await put("accessibility_display_daltonizer", "0") }
            try await put("accessibility_display_daltonizer_enabled", enabled ? "1" : "0")
        case .boldText: try await put("font_weight_adjustment", enabled ? "300" : "0")
        case .reduceTransparency, .differentiateWithoutColor, .buttonShapes:
            throw MCPToolError("\(option.title) is not a setting of Android.")
        }
    }

    public func accessibility(_ device: Device) async -> Set<AccessibilityOption> {
        let secure = (try? await adb(device, ["shell", "settings", "list", "secure"])) ?? ""
        let global = (try? await adb(device, ["shell", "settings", "list", "global"])) ?? ""
        return AccessibilityState.android(secure: secure, global: global)
    }

    public func openURL(_ device: Device, _ url: String) async throws {
        try await adb(device, ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", RemoteShell.quote(url)])
    }

    /// Shares text or a file to an app the way another app would, with `ACTION_SEND`: to the app of `app` when it is given, and
    /// otherwise to the app the system's own picker offers. A file is copied to Download first and handed over as a `content://`
    /// address of the media store with permission to read it, which is what an app expects (a `file://` one is refused).
    public func share(_ device: Device, _ content: ShareContent, app: String? = nil) async throws {
        var arguments = ["shell", "am", "start", "-a", "android.intent.action.SEND"]
        var viaHelper = false
        switch content {
        case .files(let paths) where paths.count != 1:
            arguments = try await shareSeveral(device, paths, app: app)
            viaHelper = true
        case .files(let paths):
            try await share(device, .file(paths[0]), app: app)
            return
        case .text(let text):
            arguments += ["-t", "text/plain", "--es", "android.intent.extra.TEXT", RemoteShell.quote(text)]
        case .file(let path):
            let remote = try await pushFile(device, path: path)
            let uri = try await mediaURI(of: remote, on: device)
            arguments += ["-t", Self.mimeType(ofFile: path), "--eu", "android.intent.extra.STREAM", RemoteShell.quote(uri),
                          "--grant-read-uri-permission"]
        }
        if !viaHelper, let app, !app.isEmpty { arguments += ["-p", RemoteShell.quote(app)] }
        let output = try await adb(device, arguments)
        // `am start` says it could not start anything on its standard output and still exits with 0
        if let problem = output.split(separator: "\n").first(where: { $0.hasPrefix("Error") }) {
            throw ShellError(command: "am start", exitCode: 1, stderr: app.map { "\($0) takes no shared \(content.kind): \(problem)" }
                                ?? "No app takes shared \(content.kind): \(problem)")
        }
    }

    /// Several files are shared by the helper app, which builds the `ACTION_SEND_MULTIPLE` that `am start` cannot (it has no
    /// extra that holds a list of addresses). The files go to Download, where the helper reads them once adb has given it access
    /// to all files, and are handed over as the helper's own addresses. Returns the `am start` that asks it to.
    private func shareSeveral(_ device: Device, _ paths: [String], app: String?) async throws -> [String] {
        guard let apk = helperAPK() else {
            throw ShellError(command: "share", exitCode: 1, stderr: "This build of Deckhand has no helper app for Android")
        }
        let names = paths.map { ($0 as NSString).lastPathComponent }
        // the files of a share land in one folder, where a second of the same name would replace the first
        if let twice = Dictionary(grouping: names, by: { $0 }).first(where: { $0.value.count > 1 })?.key {
            throw ShellError(command: "share", exitCode: 1, stderr: "Two of the files are named \(twice): rename one to share both.")
        }
        if names.contains(where: { $0.contains("\n") }) {
            throw ShellError(command: "share", exitCode: 1, stderr: "A file name with a line break cannot be shared.")
        }
        try await AndroidHelper(runner: runner, adbPath: sdk.adbPath, apk: apk).installIfNeeded(serial: try serial(of: device))
        // unknown to an Android before 11, where the permission to read storage the helper asks for is enough
        _ = try? await adb(device, ["shell", "appops", "set", AndroidHelper.package, "MANAGE_EXTERNAL_STORAGE", "allow"])
        for path in paths { _ = try await pushFile(device, path: path) }
        var arguments = ["shell", "am", "start", "-n", "\(AndroidHelper.package)/.ShareOutActivity",
                         "--es", "files", RemoteShell.quote(names.joined(separator: "\n")),
                         "--es", "mime", RemoteShell.quote(Self.mimeType(ofFiles: paths)),
                         "--es", "mimes", RemoteShell.quote(paths.map { Self.knownMimeType(ofFile: $0) ?? "" }.joined(separator: "\n"))]
        if let app, !app.isEmpty { arguments += ["--es", "app", RemoteShell.quote(app)] }
        return arguments
    }

    /// The type of a list of files: theirs when they are all one, `image/*` when they are of a kind, and anything otherwise.
    static func mimeType(ofFiles paths: [String]) -> String {
        let types = Set(paths.map { mimeType(ofFile: $0) })
        if types.count == 1, let only = types.first { return only }
        let kinds = Set(types.map { $0.split(separator: "/").first.map(String.init) ?? "" })
        if kinds.count == 1, let kind = kinds.first, !kind.isEmpty { return "\(kind)/*" }
        return "*/*"
    }

    static func mimeType(ofFile path: String) -> String {
        knownMimeType(ofFile: path) ?? "application/octet-stream"
    }

    /// The type of one file, or nil when its extension says none: the helper then looks at the extension itself.
    static func knownMimeType(ofFile path: String) -> String? {
        UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType
    }

    /// The `content://` address the media store gives a file on the device. The store learns of the file a moment after the scan
    /// that `pushFile` asks for, so the first looks may find nothing.
    private func mediaURI(of remotePath: String, on device: Device) async throws -> String {
        let where_ = "_data='\(remotePath.replacingOccurrences(of: "'", with: "''"))'"
        for attempt in 0..<8 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(400)) }
            let rows = try await adb(device, ["shell", "content", "query", "--uri", "content://media/external/file",
                                              "--projection", "_id", "--where", RemoteShell.quote(where_)])
            if let id = Self.mediaID(inQuery: rows) { return "content://media/external/file/\(id)" }
        }
        throw ShellError(command: "content query", exitCode: 1,
                         stderr: "The device did not index \((remotePath as NSString).lastPathComponent) in time. Try again.")
    }

    /// The `_id` of the first row `content query` printed, as in `Row: 0 _id=42`.
    static func mediaID(inQuery output: String) -> Int? {
        output.split(separator: "\n").compactMap { line -> Int? in
            guard line.hasPrefix("Row:"), let range = line.range(of: "_id=") else { return nil }
            return Int(line[range.upperBound...].prefix { $0.isNumber })
        }.first
    }

    /// Installs an `.apk`, an `.apkm` or `.xapk` (a zip of split APKs), an `.apks` set, or an `.aab` (turned into
    /// device-specific APKs with bundletool).
    public func install(_ device: Device, source: String) async throws {
        let path = try await AppPackageResolver(runner: runner, fileExtension: "apk",
                                                acceptedExtensions: ["apk", "apkm", "xapk", "aab", "apks"],
                                                temporaryDirectory: temporaryDirectory).resolve(source)
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "aab":
            let apks = "\(temporaryDirectory)/deckhand-\(UUID().uuidString).apks"
            defer { try? FileManager.default.removeItem(atPath: apks) }
            try await bundletool(["build-apks", "--bundle=\(path)", "--output=\(apks)", "--connected-device",
                                  "--device-id=\(try serial(of: device))", "--adb=\(sdk.adbPath)", "--overwrite"])
            try await installApks(device, apks)
        case "apks":
            try await installApks(device, path)
        case "apkm", "xapk":
            try await installSplits(device, bundle: path)
        default:
            try await adb(device, ["install", "-r", "-t", "-d", path])
        }
    }

    /// An `.apkm` (APKMirror) or `.xapk` is a zip of the base APK and its splits: unpacked, and installed together as one app.
    private func installSplits(_ device: Device, bundle: String) async throws {
        let directory = "\(temporaryDirectory)/deckhand-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try await runner.run("/usr/bin/unzip", ["-q", bundle, "-d", directory])
        let found = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { $0.lowercased().hasSuffix(".apk") }.sorted()
        guard !found.isEmpty else {
            throw ShellError(command: "install", exitCode: 1, stderr: "No .apk found in \((bundle as NSString).lastPathComponent)")
        }
        try await adb(device, ["install-multiple", "-r", "-t", "-d"] + found.map { "\(directory)/\($0)" })
    }

    private func installApks(_ device: Device, _ apks: String) async throws {
        try await bundletool(["install-apks", "--apks=\(apks)", "--device-id=\(try serial(of: device))",
                              "--adb=\(sdk.adbPath)"])
    }

    @discardableResult
    private func bundletool(_ arguments: [String]) async throws -> String {
        guard let tool = locateBundletool() else {
            throw MissingToolError(.bundletool, for: "Installing an .aab")
        }
        return try await runner.run(tool, arguments)
    }

    public func listApps(_ device: Device, includeSystem: Bool) async throws -> [InstalledApp] {
        let user = Set(Self.parsePackages(try await adb(device, ["shell", "pm", "list", "packages", "-3"])))
        let all = includeSystem
            ? Self.parsePackages(try await adb(device, ["shell", "pm", "list", "packages"]))
            : Array(user)
        let labels = await appLabels?.read(adb: sdk.adbPath, serial: try serial(of: device)) ?? [:]
        return all.map { InstalledApp(id: $0, name: labels[$0] ?? $0, isSystem: !user.contains($0)) }
            .sorted { InstalledApp.isOrdered($0, before: $1) }
    }

    /// Copies the APK of an app to `directory`: `<package>.apk`, or a folder `<package>` with every part for an app that comes in
    /// splits (`adb install-multiple` takes the folder's files). Says where it put it.
    public func extractApp(_ device: Device, app: String, to directory: String) async throws -> String {
        let remote = Self.parsePackages(try await adb(device, ["shell", "pm", "path", app]))
        guard !remote.isEmpty else {
            throw ShellError(command: "pm", exitCode: 1, stderr: "\(app) is not installed on \(device.name)")
        }
        if remote.count == 1 {
            let destination = ExtractedApp.freePath(in: directory, name: app, pathExtension: "apk")
            try await adb(device, ["pull", remote[0], destination])
            return destination
        }
        let folder = ExtractedApp.freePath(in: directory, name: app)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for path in remote {
            try await adb(device, ["pull", path, folder + "/" + (path as NSString).lastPathComponent])
        }
        return folder
    }

    /// The version code of every package on the device, by package name; 0 where the device does not say.
    public func installedVersions(_ device: Device) async throws -> [String: Int] {
        Self.parseVersionedPackages(try await adb(device, ["shell", "pm", "list", "packages", "--show-versioncode"]))
    }

    static func parseVersionedPackages(_ output: String) -> [String: Int] {
        var versions: [String: Int] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /^package:(\S+)(?:\s+versionCode:(\d+))?/) else { continue }
            versions[String(match.1)] = match.2.flatMap { Int($0) } ?? 0
        }
        return versions
    }

    public func launch(_ device: Device, app: String) async throws {
        try await adb(device, ["shell", "monkey", "-p", RemoteShell.quote(app), "-c",
                               "android.intent.category.LAUNCHER", "1"])
    }

    /// Copies a file into the Download folder and returns where it landed.
    @discardableResult
    public func pushFile(_ device: Device, path: String) async throws -> String {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        let destination = "/sdcard/Download/" + (path as NSString).lastPathComponent
        // adb puts a pushed folder inside an existing destination folder, so it gets the parent
        try await adb(device, ["push", path, isDirectory.boolValue ? "/sdcard/Download/" : destination])
        _ = try? await adb(device, ["shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                                    "-d", RemoteShell.quote("file://" + destination)])
        return destination
    }

    public func forceStop(_ device: Device, app: String) async throws {
        try await adb(device, ["shell", "am", "force-stop", RemoteShell.quote(app)])
    }

    public func uninstall(_ device: Device, app: String) async throws {
        try await adb(device, ["uninstall", app])
    }

    public func clearData(_ device: Device, app: String) async throws {
        try await adb(device, ["shell", "pm", "clear", RemoteShell.quote(app)])
    }

    public func setLocation(_ device: Device, latitude: Double, longitude: Double) async throws {
        try await adb(device, ["emu", "geo", "fix", Geo.format(longitude), Geo.format(latitude)])
    }

    /// A fix with a height and a speed, which is what a navigation app reads. The console takes the speed in knots, and a
    /// height and a count of satellites before it; it has no bearing, so an app that wants one works it out from the moves.
    public func setLocation(_ device: Device, sample: LocationSample) async throws {
        var arguments = ["emu", "geo", "fix", Geo.format(sample.point.longitude), Geo.format(sample.point.latitude)]
        if let speed = sample.speed {
            arguments += [Geo.format(sample.point.elevation ?? 0, digits: 1), "10", Geo.format(Geo.knots(fromMetresPerSecond: speed), digits: 2)]
        } else if let elevation = sample.point.elevation {
            arguments.append(Geo.format(elevation, digits: 1))
        }
        try await adb(device, arguments)
    }

    /// Turns the screen a quarter turn through the window manager, which every app obeys. (The emulator's own
    /// `rotate` only moves its virtual sensor: nothing happens on a home screen that does not follow it, or when
    /// auto-rotate is off, and it does not exist on a phone.) The rotation stays locked: releasing it in portrait
    /// would hand the screen back to the sensor, and an emulator whose sensor was turned springs back to landscape.
    public func rotate(_ device: Device, clockwise: Bool = true) async throws {
        var next = (try await currentRotation(device) + (clockwise ? 3 : 1)) % 4
        // a phone does not turn upside down (only a tablet does): from a landscape the next turn is back to portrait
        if next == 2 { next = 0 }
        do {
            try await adb(device, ["shell", "cmd", "window", "user-rotation", "lock", String(next)])
        } catch {
            // Android 10 and earlier have no such command
            try await adb(device, ["shell", "settings", "put", "system", "accelerometer_rotation", "0"])
            try await adb(device, ["shell", "settings", "put", "system", "user_rotation", String(next)])
        }
    }

    /// 0 portrait, 1 turned counterclockwise, 2 upside down, 3 turned clockwise.
    public func currentRotation(_ device: Device) async throws -> Int {
        // the display manager's view of the screen, which follows what apps really show (`mRotation` in the window
        // dump does not: its first match is not the default display)
        let display = (try? await adb(device, ["shell", "dumpsys display | grep -m1 -o 'mCurrentOrientation=[0-9]'"])) ?? ""
        if let digit = display.split(separator: "=").last.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { return digit }
        let setting = (try? await adb(device, ["shell", "settings", "get", "system", "user_rotation"])) ?? ""
        return Int(setting.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Slows the emulator's own network down (all of its traffic, not only what uses a proxy), or cuts it with
    /// airplane mode. The emulator console takes `<up>:<down>` in kbps and `<min>:<max>` in milliseconds.
    public func setNetwork(_ device: Device, _ conditions: NetworkConditions) async throws {
        let speed = conditions.downKbps > 0 || conditions.upKbps > 0
            ? "\(conditions.upKbps > 0 ? conditions.upKbps : 1_000_000):\(conditions.downKbps > 0 ? conditions.downKbps : 1_000_000)"
            : "full"
        try await adb(device, ["emu", "network", "speed", speed])
        try await adb(device, ["emu", "network", "delay", conditions.latencyMs > 0 ? "\(conditions.latencyMs)" : "none"])
        try await adb(device, ["shell", "cmd", "connectivity", "airplane-mode", conditions.offline ? "enable" : "disable"])
    }

    /// Looks the name of a site up from inside the emulator.
    public func networkHealth(_ device: Device) async throws -> EmulatorNetworkHealth {
        // ping exits non-zero for a lookup that fails, which is the answer here and not an error
        let output: String
        do {
            output = try await adb(device, ["shell", NetworkRepair.probe])
        } catch let error as ShellError where !error.stderr.isEmpty {
            output = error.stderr
        }
        return NetworkRepair.health(fromProbe: output)
    }

    /// Points the guest's lookups at `server`, a DNS server that answers, instead of the emulator's stuck forwarder. It lasts
    /// until the emulator restarts (Private DNS stays off), and needs an image that has `su` (`NetworkRepairError.needsRoot` otherwise).
    public func redirectDNS(_ device: Device, to server: String) async throws {
        try await adb(device, ["shell", NetworkRepair.privateDNSOffScript])
        do {
            try await adb(device, ["shell", "su 0 sh -c " + RemoteShell.quote(NetworkRepair.redirectDNSScript(to: server))])
        } catch let error as ShellError {
            let message = error.stderr.lowercased()
            if message.contains("su:") || message.contains("not found") || error.exitCode == 127 { throw NetworkRepairError.needsRoot }
            throw error
        }
    }

    /// Turns the guest's radios off and on, which makes Android look at its connection again.
    public func resetGuestNetwork(_ device: Device) async throws {
        try await adb(device, ["shell", "cmd connectivity airplane-mode enable; sleep 2; cmd connectivity airplane-mode disable"])
    }

    /// Turns the guest's Wi-Fi off and on, which makes it join its network again: an emulator can stay without Wi-Fi ("not connected")
    /// while its mobile data works, and the probe, which goes out by whatever works, says nothing is wrong.
    public func resetGuestWifi(_ device: Device) async throws {
        try await adb(device, ["shell", "svc wifi disable; sleep 2; svc wifi enable"])
    }

    /// What the guest's Wi-Fi is doing; nil when it could not be asked.
    public func wifiHealth(_ device: Device) async -> EmulatorWifiHealth? {
        // the probe ends well whatever the guest says
        guard let output = try? await adb(device, ["shell", NetworkRepair.wifiProbe]) else { return nil }
        return NetworkRepair.wifiHealth(fromProbe: output)
    }

    /// Quits the Wi-Fi access point that all emulators share (`netsimd`), which the next emulator to start launches again, with the
    /// DNS servers that emulator was given. The emulators that run do not find it again: they have to be stopped first and started after.
    public func stopWifiDaemon() async {
        let daemon = URL(fileURLWithPath: sdk.emulatorPath).deletingLastPathComponent().appendingPathComponent("netsimd").path
        // pkill exits 1 when nothing runs, which is what was asked for
        _ = try? await runner.run("/usr/bin/pkill", ["-f", daemon])
    }

    /// Joins the emulator's Wi-Fi by name. Android switches a network off for a while when its DHCP fails once (and finds "No candidates"
    /// at every scan), which turning the Wi-Fi off and on does not undo; asking for the network does. `AndroidWifi` is the access point
    /// every emulator has.
    public func joinGuestWifi(_ device: Device) async throws {
        try await adb(device, ["shell", "cmd wifi connect-network AndroidWifi open"])
    }

    /// What the guest says of its Wi-Fi (`Wifi is connected to "AndroidWifi"`, `Wifi is not connected`, `Wifi is disabled`), when it says.
    public func wifiStatus(_ device: Device) async -> String? {
        guard let output = try? await adb(device, ["shell", "cmd wifi status"]) else { return nil }
        return NetworkRepair.wifiLine(fromStatus: output)
    }

    /// Switches a radio of the guest on or off, as the quick settings do.
    public func setRadio(_ radio: AndroidRadio, enabled: Bool, on device: Device) async throws {
        try await adb(device, ["shell", radio.command(enabled: enabled)])
    }

    /// Which radios are on. One the guest has no setting for is left out.
    public func radioStates(of device: Device) async -> [AndroidRadio: Bool] {
        guard let output = try? await adb(device, ["shell", AndroidRadio.stateScript]) else { return [:] }
        return AndroidRadio.states(fromScript: output)
    }

    /// The DNS servers to try for the guest, best first: the ones the Mac uses now, as the guest reaches them, then public ones.
    public func dnsCandidates() async -> [String] {
        let output = (try? await runner.run("/usr/sbin/scutil", ["--dns"])) ?? ""
        var servers = NetworkRepair.hostDNSServers(fromScutil: output)
        for server in NetworkRepair.publicDNS where !servers.contains(server) { servers.append(server) }
        return servers
    }

    public func setAnimations(_ device: Device, enabled: Bool) async throws {
        for key in ["window_animation_scale", "transition_animation_scale", "animator_duration_scale"] {
            try await adb(device, ["shell", "settings", "put", "global", key, enabled ? "1" : "0"])
        }
    }

    public func setShowTaps(_ device: Device, enabled: Bool) async throws {
        try await adb(device, ["shell", "settings", "put", "system", "show_touches", enabled ? "1" : "0"])
    }

    /// Android keeps its keyboard off the screen while a hardware keyboard is attached unless `show_ime_with_hard_keyboard` is on,
    /// and while the input method is one a test tool left behind (it draws nothing). `show` turns that setting on and puts a
    /// visible input method back when needed; otherwise the setting goes back to off. Returns what changed, for the person.
    public func setSoftKeyboard(_ device: Device, show: Bool) async throws -> String {
        try await adb(device, ["shell", "settings", "put", "secure", "show_ime_with_hard_keyboard", show ? "1" : "0"])
        guard show else { return "The keyboard shows as the device decides" }
        let current = try await adb(device, ["shell", "settings", "get", "secure", "default_input_method"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let remembered = try? await adb(device, ["shell", "settings", "get", "secure", "agent_device_ime_helper_previous_ime"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let enabled = (try await adb(device, ["shell", "ime", "list", "-s"])).split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let method = AndroidKeyboard.visibleMethod(current: current, remembered: remembered, enabled: enabled) else {
            return "The keyboard shows even with a hardware keyboard"
        }
        try await adb(device, ["shell", "ime", "set", RemoteShell.quote(method)])
        return "The keyboard shows, and \(method.split(separator: "/").first.map(String.init) ?? method) is the input method again"
    }

    /// Hangs a picture on the wall or the table of the virtual scene, which the emulator's camera looks at when it is the virtual scene
    /// (the camera does not have to start again); without a path the emulator's own picture comes back.
    public func setVirtualSceneImage(_ device: Device, surface: VirtualSceneSurface, path: String?) async throws {
        let output = try await adb(device, ["emu", "virtualscene-image", surface.rawValue] + (path.map { [$0] } ?? []))
        if output.contains("KO") { throw ShellError(command: "virtualscene-image", exitCode: 1, stderr: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func reboot(_ device: Device) async throws {
        try await adb(device, ["reboot"])
    }

    public func openScrcpy(_ device: Device, exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) async throws {
        guard let scrcpy = OptionalTool.scrcpy.locate(exists: exists) else {
            throw MissingToolError(.scrcpy, for: "Opening a scrcpy window")
        }
        try await runner.launchDetached(scrcpy, ["-s", try serial(of: device), "--window-title", device.name],
                                        failureWindow: .seconds(2))
    }

    public func openShell(_ device: Device) async throws {
        try await TerminalLauncher.open("\(TerminalLauncher.quote(sdk.adbPath)) -s \(try serial(of: device)) shell",
                                        in: terminal, runner: runner)
    }

    public func openLogs(_ device: Device) async throws {
        try await TerminalLauncher.open("\(TerminalLauncher.quote(sdk.adbPath)) -s \(try serial(of: device)) logcat",
                                        in: terminal, runner: runner)
    }

    public func revealStorage(_ device: Device) async throws {
        try await runner.run("/usr/bin/open", ["\(avdHome)/\(device.name).avd"])
    }

    static func parsePackages(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("package:") }
            .map { String($0.dropFirst("package:".count)) }
    }

    private func serial(of device: Device) throws -> String {
        guard let serial = device.serial else {
            throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
        }
        return serial
    }

    @discardableResult
    private func adb(_ device: Device, _ arguments: [String]) async throws -> String {
        try await runner.run(sdk.adbPath, ["-s", try serial(of: device)] + arguments)
    }
}

/// iPhones and iPads over USB or Wi-Fi, driven by `devicectl`.
public struct PhysicalIOSTools: Sendable {
    private let runner: any ShellRunner
    private let namer: CaptureNamer
    private let temporaryDirectory: String
    private let xcrun = "/usr/bin/xcrun"

    public init(runner: any ShellRunner) {
        self.init(runner: runner, namer: .live, temporaryDirectory: NSTemporaryDirectory())
    }

    init(runner: any ShellRunner, namer: CaptureNamer, temporaryDirectory: String) {
        self.runner = runner
        self.namer = namer
        self.temporaryDirectory = temporaryDirectory
    }

    public func screenshot(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "png")
        try await devicectl(["capture", "screenshot", "--device", device.id, "--destination", path])
        return path
    }

    public func startRecording(_ device: Device, directory: String) async throws -> String {
        let path = namer.path(in: directory, device: device, fileExtension: "mov")
        try await runner.launchDetached(xcrun, ["devicectl", "device", "capture", "screen-record",
                                                "--device", device.id, "--destination", path],
                                        failureWindow: .seconds(2))
        return path
    }

    public func stopRecording(_ device: Device) async throws {
        try await runner.run("/usr/bin/pkill", ["-INT", "-f", "capture screen-record --device \(device.id)"])
    }

    public func install(_ device: Device, source: String) async throws {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if trimmed.lowercased().hasSuffix(".ipa"), !trimmed.hasPrefix("http") {
            path = (trimmed as NSString).expandingTildeInPath
        } else {
            path = try await AppPackageResolver(runner: runner, fileExtension: "app",
                                                temporaryDirectory: temporaryDirectory).resolve(trimmed)
        }
        try await devicectl(["install", "app", "--device", device.id, path])
    }

    public func listApps(_ device: Device, includeSystem: Bool) async throws -> [InstalledApp] {
        var arguments = ["info", "apps", "--device", device.id, "-j", "-", "--omit-deprecated-fields-in-json"]
        if includeSystem { arguments.append("--include-all-apps") }
        return try DeviceCtlParser.parseApps(json: try await devicectl(arguments))
    }

    public func launch(_ device: Device, app: String) async throws {
        try await devicectl(["process", "launch", "--device", device.id, "--terminate-existing", app])
    }

    /// Quits an app: the process that is the app's own executable (not its extensions) is looked up, as `devicectl` ends a process by
    /// its number.
    public func terminate(_ device: Device, app: String) async throws {
        let apps = try await devicectl(["info", "apps", "--device", device.id, "-j", "-", "--omit-deprecated-fields-in-json", "--include-all-apps"])
        guard let bundle = DeviceCtlParser.appURLs(json: apps)[app] else {
            throw ShellError(command: "devicectl", exitCode: 1, stderr: "\(app) is not installed on \(device.name)")
        }
        let processes = try await devicectl(["info", "processes", "--device", device.id, "-j", "-", "--omit-deprecated-fields-in-json"])
        guard let pid = DeviceCtlParser.processID(ofAppAt: bundle, json: processes) else { return }
        try await devicectl(["process", "terminate", "--device", device.id, "--pid", String(pid)])
    }

    public func setAppearance(_ device: Device, dark: Bool) async throws {
        try await devicectl(["settings", "appearance", "--device", device.id, "--mode", dark ? "dark" : "light"])
    }

    public func openURL(_ device: Device, _ url: String) async throws {
        try await devicectl(["process", "openURL", "--device", device.id, url])
    }

    /// Makes the phone believe it is there (it keeps believing until `clearLocation`, which needs a developer-mode phone).
    public func setLocation(_ device: Device, latitude: Double, longitude: Double) async throws {
        try await devicectl(["simulate", "location", "coordinate", "--device", device.id,
                             "--latitude", Geo.format(latitude), "--longitude", Geo.format(longitude)])
    }

    public func clearLocation(_ device: Device) async throws {
        try await devicectl(["simulate", "location", "clear", "--device", device.id])
    }

    public func reboot(_ device: Device) async throws {
        try await devicectl(["reboot", "--device", device.id])
    }

    /// One picture of the screen, for a mirror that has no USB capture to take it from.
    public func captureFrame(_ device: Device) async throws -> Data {
        let path = "\(temporaryDirectory)/deckhand-frame-\(device.id).png"
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await withDeadline(.seconds(10), "devicectl capture") {
            try await devicectl(["capture", "screenshot", "--device", device.id, "--destination", path])
        }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    public func uninstall(_ device: Device, app: String) async throws {
        try await devicectl(["uninstall", "app", "--device", device.id, app])
    }

    /// `devicectl` says what a phone cannot do with "The capability “X” is not supported by this device": an older phone lacks some.
    @discardableResult
    private func devicectl(_ arguments: [String]) async throws -> String {
        do {
            return try await runner.run(xcrun, ["devicectl", "device"] + arguments)
        } catch let error as ShellError {
            if let range = error.stderr.range(of: #"capability “([^”]+)” is not supported by this device"#, options: .regularExpression) {
                let capability = error.stderr[range].split(separator: "“").last?.split(separator: "”").first ?? "That"
                throw ShellError(command: error.command, exitCode: error.exitCode,
                                 stderr: "This phone does not support “\(capability)”: its iOS or its model lacks it.")
            }
            // CoreDevice answers "not able to fulfill the requested usage assertion" for a phone it cannot reach
            if error.stderr.contains("error 4016") {
                throw ShellError(command: error.command, exitCode: error.exitCode, stderr: DeviceCtlParser.unreachableNote + ".")
            }
            throw error
        }
    }
}
