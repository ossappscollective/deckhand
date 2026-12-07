import Foundation

/// What a device shows over its picture for the person who designs for it: a mock-up of the screen over the live one, and a grid.
/// Kept for each device, so that the overlay of a screen is still there the next time the device is looked at.
public struct DesignSettings: Codable, Equatable, Sendable {
    public struct Overlay: Codable, Equatable, Sendable {
        /// How the image is laid on the screen.
        public enum Fit: String, Codable, CaseIterable, Identifiable, Sendable {
            /// As big as it can be and still be all there, centred.
            case screen
            /// As wide as the screen, from the top: how a mock-up of a screen is usually drawn.
            case width
            /// One pixel of the image on one pixel of the screen, from the top left.
            case actual

            public var id: String { rawValue }

            public var title: String {
                switch self {
                case .screen: "Fit the screen"
                case .width: "Match the width"
                case .actual: "Actual pixels"
                }
            }
        }

        public var path: String
        /// 0 (not there) to 1 (the live screen hidden).
        public var opacity = 0.5
        public var fit = Fit.width
        /// Where it is moved to, in pixels of the screen, and how much it is scaled on top of the fit.
        public var offsetX = 0.0
        public var offsetY = 0.0
        public var scale = 1.0
        /// What differs between the picture and the live screen shows, and what is the same is black.
        public var difference = false
        public var isVisible = true

        public init(path: String) { self.path = path }
    }

    public struct Grid: Codable, Equatable, Sendable {
        public var isVisible = false
        /// The distance between lines, in points or dp.
        public var spacing = 8.0
        /// Lines at the margins of a layout, in points or dp from each side; 0 for none.
        public var margin = 16.0
        public var showsCenter = false

        public init() {}
    }

    public var overlay: Overlay?
    public var grid = Grid()
    /// The bars, cutouts and safe area of the device drawn over its screen, as the device is turned now.
    public var showsInsets = false

    public init() {}

    private enum CodingKeys: String, CodingKey { case overlay, grid, showsInsets }

    /// Settings kept by an earlier version have no `showsInsets`.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        overlay = try values.decodeIfPresent(Overlay.self, forKey: .overlay)
        grid = try values.decodeIfPresent(Grid.self, forKey: .grid) ?? Grid()
        showsInsets = try values.decodeIfPresent(Bool.self, forKey: .showsInsets) ?? false
    }

    public var isDefault: Bool { self == DesignSettings() }
}

/// Where an overlay image goes on the screen, in pixels of the screen.
public enum OverlayLayout {
    public static func frame(of overlay: DesignSettings.Overlay, imageWidth: Double, imageHeight: Double,
                             screenWidth: Double, screenHeight: Double) -> (x: Double, y: Double, width: Double, height: Double) {
        guard imageWidth > 0, imageHeight > 0, screenWidth > 0, screenHeight > 0 else { return (0, 0, 0, 0) }
        var scale: Double
        var originX = 0.0, originY = 0.0
        switch overlay.fit {
        case .screen:
            scale = min(screenWidth / imageWidth, screenHeight / imageHeight)
            originX = (screenWidth - imageWidth * scale) / 2
            originY = (screenHeight - imageHeight * scale) / 2
        case .width:
            scale = screenWidth / imageWidth
        case .actual:
            scale = 1
        }
        scale *= max(overlay.scale, 0.01)
        return (originX + overlay.offsetX, originY + overlay.offsetY, imageWidth * scale, imageHeight * scale)
    }
}

/// The design settings of every device, in the user defaults.
public final class DesignStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard, key: String = "designSettings") {
        self.defaults = defaults
        self.key = key
    }

    private func all() -> [String: DesignSettings] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: DesignSettings].self, from: data)) ?? [:]
    }

    public func settings(for deviceId: String) -> DesignSettings {
        lock.withLock { all()[deviceId] ?? DesignSettings() }
    }

    /// Settings that are what a device has with none are not kept.
    public func set(_ settings: DesignSettings, for deviceId: String) {
        lock.withLock {
            var stored = all()
            stored[deviceId] = settings.isDefault ? nil : settings
            if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: key) }
        }
    }
}
