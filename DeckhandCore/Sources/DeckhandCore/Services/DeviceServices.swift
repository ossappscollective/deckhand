import Foundation

public enum DeviceServicesError: LocalizedError, Equatable, Sendable {
    case unsupported(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let reason), .failed(let reason): reason
        }
    }
}

/// What the system asks an app's person for: a service of an iOS simulator, as `simctl privacy` names it.
public enum SimulatorPermission: String, CaseIterable, Sendable, Identifiable {
    case calendar, contacts, contactsLimited = "contacts-limited", location, locationAlways = "location-always"
    case photos, photosAdd = "photos-add", mediaLibrary = "media-library", microphone, motion, reminders, siri

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .contactsLimited: "Contacts (basic info)"
        case .location: "Location (while in use)"
        case .locationAlways: "Location (always)"
        case .photos: "Photos"
        case .photosAdd: "Photos (add only)"
        case .mediaLibrary: "Media library"
        case .microphone: "Microphone"
        case .motion: "Motion and fitness"
        case .reminders: "Reminders"
        case .siri: "Siri"
        }
    }
}

public enum PermissionAction: String, Sendable { case grant, revoke, reset }

/// A runtime permission of an Android app and whether it has it.
public struct AndroidPermission: Identifiable, Equatable, Sendable {
    public let name: String
    public var isGranted: Bool

    public var id: String { name }
    /// `android.permission.ACCESS_FINE_LOCATION` reads as `ACCESS_FINE_LOCATION`.
    public var shortName: String { name.hasPrefix("android.permission.") ? String(name.dropFirst("android.permission.".count)) : name }

    public init(name: String, isGranted: Bool) {
        self.name = name
        self.isGranted = isGranted
    }
}

public enum Biometric: String, CaseIterable, Sendable {
    case enroll, unenroll, match, noMatch

    public var title: String {
        switch self {
        case .enroll: "Enroll"
        case .unenroll: "Remove Enrollment"
        case .match: "Matching Face or Finger"
        case .noMatch: "Non-matching"
        }
    }
}

/// What a device can be told to receive or to have, for testing an app: a notification, a permission, a battery level, a text
/// message, a finger on the sensor, a language. Each is a command of the simulator's or the emulator's.
public struct DeviceServices: Sendable {
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let locateBaguette: @Sendable () -> String?

    public init(runner: any ShellRunner = ProcessShellRunner(),
                locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() },
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.locateBaguette = locateBaguette
        self.locateSDK = locateSDK
    }

    /// The id (bundle id, package name) of the app that is showing on the device, or nil when the home screen is, or when it
    /// cannot be told (an iOS simulator needs Baguette to say what is in front).
    public func foregroundApp(on device: Device) async -> String? {
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            guard let target = try? adb(device),
                  let output = try? await runner.run(target.path, ["-s", target.serial, "shell",
                                                                   "dumpsys activity activities | grep -m3 -E 'topResumedActivity|ResumedActivity'"])
            else { return nil }
            return LogAppDiscovery.parseForegroundPackage(output)
        case (.ios, false):
            // the process that owns the screen, then which app that process is
            guard let baguette = locateBaguette(),
                  let json = try? await runner.run(baguette, ["describe-ui", "--udid", device.id]),
                  let pid = BaguetteTreeParser.parseTree(json)?.processId,
                  let listing = try? await runner.run("/usr/bin/xcrun", ["simctl", "spawn", device.id, "launchctl", "list"])
            else { return nil }
            return SimulatorProcesses.bundleId(ofProcess: pid, in: listing)
        case (.ios, true):
            return nil
        }
    }

    private func adb(_ device: Device) throws -> (path: String, serial: String) {
        guard let sdk = locateSDK() else { throw DeviceServicesError.unsupported("Android SDK not found — set path in Settings") }
        guard let serial = device.serial else { throw DeviceServicesError.unsupported("\(device.name) is not running") }
        return (sdk.adbPath, serial)
    }

    private func simulatorOnly(_ device: Device, _ what: String) throws {
        guard device.platform == .ios, !device.isPhysical else {
            throw DeviceServicesError.unsupported("\(what) is for an iOS simulator.")
        }
    }

    /// The emulator's console takes these: a phone has no console.
    private func emulator(_ device: Device, _ what: String) throws -> (path: String, serial: String) {
        let target = try adb(device)
        guard device.platform == .android, !device.isPhysical, target.serial.hasPrefix("emulator-") else {
            throw DeviceServicesError.unsupported("\(what) is for an Android emulator.")
        }
        return target
    }

    private func console(_ device: Device, _ what: String, _ arguments: [String]) async throws {
        let target = try emulator(device, what)
        let output = try await runner.run(target.path, ["-s", target.serial, "emu"] + arguments)
        // the console says KO and why, and still exits 0
        if let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("KO") }) {
            throw DeviceServicesError.failed(String(line.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
        }
    }

    // MARK: Notifications

    /// The payload of a push, as `simctl push` takes it.
    static func payload(title: String, body: String, badge: Int?, sound: Bool) throws -> Data {
        var aps: [String: Any] = ["alert": ["title": title, "body": body]]
        if let badge { aps["badge"] = badge }
        if sound { aps["sound"] = "default" }
        return try JSONSerialization.data(withJSONObject: ["aps": aps], options: [.sortedKeys])
    }

    /// iOS simulator: a push for `app`, which the system hands over as if Apple's servers sent it (the app must have asked
    /// to show notifications). Android: a notification of the system, which has no app to send it as.
    public func sendNotification(title: String, body: String, app: String?, badge: Int? = nil, sound: Bool = true,
                                 on device: Device) async throws {
        if device.platform == .android {
            let target = try adb(device)
            _ = try await runner.run(target.path, ["-s", target.serial, "shell", "cmd", "notification", "post", "-t", title,
                                                   "deckhand", body])
            return
        }
        try simulatorOnly(device, "A push notification")
        guard let app, !app.isEmpty else { throw DeviceServicesError.failed("Choose the app the push is for.") }
        let file = NSTemporaryDirectory() + "deckhand-push-\(UUID().uuidString).json"
        try Self.payload(title: title, body: body, badge: badge, sound: sound).write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        do {
            _ = try await runner.run("/usr/bin/xcrun", ["simctl", "push", device.id, app, file])
        } catch let error as ShellError where error.stderr.contains("not authorized") {
            throw DeviceServicesError.failed("\(app) has not been allowed to show notifications: it has to ask for them itself: open it and accept its prompt.")
        }
    }

    // MARK: Permissions

    public func setPermission(_ service: SimulatorPermission, _ action: PermissionAction, app: String?, on device: Device) async throws {
        try simulatorOnly(device, "These permissions are")
        if action != .reset, app?.isEmpty != false { throw DeviceServicesError.failed("Choose an app.") }
        _ = try await runner.run("/usr/bin/xcrun", ["simctl", "privacy", device.id, action.rawValue, service.rawValue] + (app.map { [$0] } ?? []))
    }

    /// Every service at once.
    public func setAll(_ action: PermissionAction, app: String?, on device: Device) async throws {
        try simulatorOnly(device, "These permissions are")
        if action != .reset, app?.isEmpty != false { throw DeviceServicesError.failed("Choose an app.") }
        _ = try await runner.run("/usr/bin/xcrun", ["simctl", "privacy", device.id, action.rawValue, "all"] + (app.map { [$0] } ?? []))
    }

    public func androidPermissions(of app: String, on device: Device) async throws -> [AndroidPermission] {
        guard device.platform == .android else { throw DeviceServicesError.unsupported("This list is for an Android app.") }
        let target = try adb(device)
        let dump = try await runner.run(target.path, ["-s", target.serial, "shell", "dumpsys", "package", app])
        return Self.parsePermissions(dump)
    }

    /// The permissions a person is asked about: `runtime permissions:` of `dumpsys package`, one `name: granted=true, flags=[…]` each.
    static func parsePermissions(_ dump: String) -> [AndroidPermission] {
        var found: [AndroidPermission] = []
        var seen: Set<String> = []
        var inSection = false
        var indent = 0
        for line in dump.split(whereSeparator: \.isNewline) {
            let leading = line.prefix { $0 == " " }.count
            let text = line.trimmingCharacters(in: .whitespaces)
            if text == "runtime permissions:" {
                inSection = true
                indent = leading
                continue
            }
            guard inSection else { continue }
            if leading <= indent { inSection = false; continue }
            guard let colon = text.firstIndex(of: ":"), text[text.index(after: colon)...].contains("granted=") else { continue }
            let name = String(text[..<colon])
            guard !seen.contains(name) else { continue }
            seen.insert(name)
            found.append(AndroidPermission(name: name, isGranted: text.contains("granted=true")))
        }
        return found.sorted { $0.name < $1.name }
    }

    public func setAndroidPermission(_ name: String, granted: Bool, app: String, on device: Device) async throws {
        guard device.platform == .android else { throw DeviceServicesError.unsupported("This is for an Android app.") }
        let target = try adb(device)
        _ = try await runner.run(target.path, ["-s", target.serial, "shell", "pm", granted ? "grant" : "revoke", app, name])
    }

    // MARK: Language

    /// The language of one app: an Android app (13 or later) is told through the locale manager and redraws; an iOS app is
    /// started again with the language as its launch arguments.
    public func setLanguage(_ tag: String, app: String, on device: Device) async throws {
        let language = tag.replacingOccurrences(of: "_", with: "-")
        guard language.range(of: "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil else {
            throw DeviceServicesError.failed("“\(tag)” is not a language tag such as fr or pt-BR.")
        }
        if device.platform == .android {
            let target = try adb(device)
            _ = try await runner.run(target.path, ["-s", target.serial, "shell", "cmd", "locale", "set-app-locales", app, "--locales", language])
            return
        }
        try simulatorOnly(device, "Launching in a language")
        let underscore = language.replacingOccurrences(of: "-", with: "_")
        _ = try? await runner.run("/usr/bin/xcrun", ["simctl", "terminate", device.id, app])
        _ = try await runner.run("/usr/bin/xcrun", ["simctl", "launch", device.id, app, "-AppleLanguages", "(\(language))", "-AppleLocale", underscore])
    }

    // MARK: Emulator console

    public func setBattery(level: Int?, charging: Bool?, on device: Device) async throws {
        if let level {
            guard (0...100).contains(level) else { throw DeviceServicesError.failed("A battery level is 0 to 100.") }
            try await console(device, "The battery", ["power", "capacity", String(level)])
        }
        if let charging { try await console(device, "The battery", ["power", "status", charging ? "charging" : "discharging"]) }
    }

    public func sendSMS(from number: String, text: String, on device: Device) async throws {
        guard number.range(of: "^[0-9+]{3,20}$", options: .regularExpression) != nil else {
            throw DeviceServicesError.failed("A number is digits, with a + at the start if it has one.")
        }
        try await console(device, "A text message", ["sms", "send", number, text])
    }

    public func call(from number: String, on device: Device) async throws {
        guard number.range(of: "^[0-9+]{3,20}$", options: .regularExpression) != nil else {
            throw DeviceServicesError.failed("A number is digits, with a + at the start if it has one.")
        }
        try await console(device, "A call", ["gsm", "call", number])
    }

    public func endCall(from number: String, on device: Device) async throws {
        try await console(device, "A call", ["gsm", "cancel", number])
    }

    /// A finger on the emulator's sensor: id 1 is the first that was enrolled in Settings.
    public func touchFingerprint(id: Int = 1, on device: Device) async throws {
        try await console(device, "The fingerprint sensor", ["finger", "touch", String(id)])
    }

    // MARK: Biometrics of a simulator

    public func biometric(_ action: Biometric, on device: Device) async throws {
        try simulatorOnly(device, "Face ID and Touch ID are")
        func notify(_ arguments: [String]) async throws {
            _ = try await runner.run("/usr/bin/xcrun", ["simctl", "spawn", device.id, "notifyutil"] + arguments)
        }
        switch action {
        case .enroll, .unenroll:
            try await notify(["-s", "com.apple.BiometricKit.enrollmentChanged", action == .enroll ? "1" : "0"])
            try await notify(["-p", "com.apple.BiometricKit.enrollmentChanged"])
        case .match, .noMatch:
            // Face ID and Touch ID listen to their own names, and a phone has only one of them
            let result = action == .match ? "match" : "nomatch"
            try await notify(["-p", "com.apple.BiometricKit_Sim.pearl.\(result)"])
            try await notify(["-p", "com.apple.BiometricKit_Sim.fingerTouch.\(result)"])
        }
    }
}
