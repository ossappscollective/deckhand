import Foundation

/// Where one camera of an Android emulator gets its picture. The emulator takes it as `-camera-back` and `-camera-front` at its start.
public struct AndroidCameraSource: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// What the virtual device's own settings say.
        case asConfigured
        /// The emulator's software camera (a moving test picture).
        case emulated
        /// A camera of this Mac.
        case webcam
        /// A 3D room with posters on the wall and the table, which the camera looks at.
        case virtualScene
        case image
        case video
        /// A panorama picture: turning the device looks around in it.
        case panorama

        public var title: String {
            switch self {
            case .asConfigured: "As the device is set up"
            case .emulated: "Emulated"
            case .webcam: "Webcam of this Mac"
            case .virtualScene: "Virtual scene"
            case .image: "Image"
            case .video: "Video"
            case .panorama: "Panorama"
            }
        }

        /// Whether the source is a file of this Mac.
        public var needsFile: Bool { self == .image || self == .video || self == .panorama }
    }

    public var kind: Kind
    /// For a webcam its name (`NectarLink Webcam`: the label the emulator gives it, `webcam0`, changes with the cameras that are
    /// connected), for an image, a video or a panorama the path of the file.
    public var value: String?

    public init(_ kind: Kind, value: String? = nil) {
        self.kind = kind
        self.value = value
    }

    public static let asConfigured = AndroidCameraSource(.asConfigured)

    /// The name of the webcam of a webcam source.
    public var webcamName: String? { kind == .webcam ? value : nil }

    /// What follows `-camera-back` or `-camera-front`; nil leaves the device's own setting alone, and so does a source that
    /// lacks its webcam (it is not connected now) or its file. `webcams` are the cameras connected now.
    public func argument(webcams: [AndroidWebcam] = []) -> String? {
        switch kind {
        case .asConfigured: nil
        case .emulated: "emulated"
        case .virtualScene: "virtualscene"
        case .webcam: AndroidWebcam.resolve(value, in: webcams)?.label
        case .image: value.map { "imagefile:\($0)" }
        case .video: value.map { "videofile:\($0)" }
        case .panorama: value.map { "image360:\($0)" }
        }
    }
}

/// The two cameras of an emulator.
public struct AndroidCameraSetup: Codable, Equatable, Sendable {
    public var front: AndroidCameraSource
    public var back: AndroidCameraSource

    public init(front: AndroidCameraSource = .asConfigured, back: AndroidCameraSource = .asConfigured) {
        self.front = front
        self.back = back
    }

    public var isDefault: Bool { self == AndroidCameraSetup() }

    /// The arguments for the start of the emulator. A flag that is among `typed` (the user wrote it in the launch options) is theirs.
    public func arguments(typed: [String] = [], webcams: [AndroidWebcam] = []) -> [String] {
        var result: [String] = []
        if let back = back.argument(webcams: webcams), !typed.contains("-camera-back") { result += ["-camera-back", back] }
        if let front = front.argument(webcams: webcams), !typed.contains("-camera-front") { result += ["-camera-front", front] }
        return result
    }

    var usesWebcam: Bool { front.kind == .webcam || back.kind == .webcam }
}

/// The camera choice of each virtual device, kept where the app keeps its settings.
public struct AndroidCameraStore: @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ avd: String) -> String { "androidCamera.\(avd)" }

    public func setup(for avd: String) -> AndroidCameraSetup {
        defaults.data(forKey: key(avd)).flatMap { try? JSONDecoder().decode(AndroidCameraSetup.self, from: $0) } ?? AndroidCameraSetup()
    }

    public func save(_ setup: AndroidCameraSetup, for avd: String) {
        if setup.isDefault {
            defaults.removeObject(forKey: key(avd))
        } else if let data = try? JSONEncoder().encode(setup) {
            defaults.set(data, forKey: key(avd))
        }
    }
}

/// A camera of this Mac that the emulator can use, from `emulator -webcam-list`.
public struct AndroidWebcam: Equatable, Sendable, Identifiable {
    /// `webcam0`: what `-camera-back` takes.
    public let label: String
    public let name: String
    public var id: String { label }

    public init(label: String, name: String) {
        self.label = label
        self.name = name
    }

    /// The camera a name or a label points to, for what shows it; nil for none given.
    public static func named(_ value: String?, in webcams: [AndroidWebcam]) -> AndroidWebcam? {
        value == nil ? nil : resolve(value, in: webcams)
    }

    /// The camera a choice means: by its label or its name, and with none given the first one.
    static func resolve(_ value: String?, in webcams: [AndroidWebcam]) -> AndroidWebcam? {
        guard let value, !value.isEmpty else { return webcams.first }
        return webcams.first { $0.label == value } ?? webcams.first { $0.name.caseInsensitiveCompare(value) == .orderedSame }
            ?? webcams.first { $0.name.localizedCaseInsensitiveContains(value) }
    }

    static func parse(_ output: String) -> [AndroidWebcam] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            guard let name = line.firstMatch(of: /Camera '(.+?)' can be specified by label as '(webcam\d+)'/) else { return nil }
            return AndroidWebcam(label: String(name.2), name: String(name.1))
        }
    }
}

/// A side of the virtual scene a poster can hang on.
public enum VirtualSceneSurface: String, Sendable, CaseIterable {
    case wall, table
}
