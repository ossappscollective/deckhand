import DriveKit
import DriveNFS
import Foundation

/// Whether Finder is kept from making thumbnails on a mounted device. A thumbnail reads (part of) every file in a folder, which over
/// adb is slow and hides the files that matter.
public enum DriveThumbnailPolicy: String, Codable, Sendable, CaseIterable {
    /// Finder does what it does on any volume.
    case generate
    /// `.ql_disablethumbnails` is created at the top of the volume (the export keeps it in memory: it never reaches the device).
    case skip
}

/// How a device is put on the Mac as a drive and as a Finder location. Stored by the app (`DriveSettingsStore`) and read each
/// time something is mounted, so a change applies to the next mount.
public struct DriveSettings: Codable, Equatable, Sendable {
    public static let defaultBaseFolder = "/Volumes"
    /// Where drives go when the base folder cannot be created in by this user (on a stock Mac `/Volumes` belongs to root).
    public static var fallbackBaseFolder: String { NSHomeDirectory() + "/Deckhand" }
    public static let defaultDeviceRoot = "/storage/emulated/0"

    /// The folder the mount points are made in: `/Volumes/<device>` shows under Locations in Finder's sidebar.
    public var baseFolder: String
    public var readOnly: Bool
    /// `false` keeps the volume out of Finder's sidebar and desktop (`nobrowse`).
    public var browsable: Bool
    public var thumbnails: DriveThumbnailPolicy
    /// The folder of the device that the drive and the Finder location start at.
    public var deviceRoot: String
    /// The most file content kept in memory per device.
    public var fileCacheMegabytes: Int
    /// The NFS server's cache of file reads, per device.
    public var readCacheMegabytes: Int
    /// The most files and folders remembered per device.
    public var maxCachedItems: Int

    public init(baseFolder: String = DriveSettings.defaultBaseFolder, readOnly: Bool = false, browsable: Bool = true,
                thumbnails: DriveThumbnailPolicy = .generate, deviceRoot: String = DriveSettings.defaultDeviceRoot,
                fileCacheMegabytes: Int = 64, readCacheMegabytes: Int = 16, maxCachedItems: Int = 200_000) {
        self.baseFolder = baseFolder
        self.readOnly = readOnly
        self.browsable = browsable
        self.thumbnails = thumbnails
        self.deviceRoot = deviceRoot
        self.fileCacheMegabytes = fileCacheMegabytes
        self.readCacheMegabytes = readCacheMegabytes
        self.maxCachedItems = maxCachedItems
    }

    /// A missing or odd field falls back to its default, so settings written by an older version still load.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DriveSettings()
        let base = try container.decodeIfPresent(String.self, forKey: .baseFolder) ?? defaults.baseFolder
        baseFolder = base.hasPrefix("/") ? base : defaults.baseFolder
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? defaults.readOnly
        browsable = try container.decodeIfPresent(Bool.self, forKey: .browsable) ?? defaults.browsable
        thumbnails = (try? container.decodeIfPresent(DriveThumbnailPolicy.self, forKey: .thumbnails)) ?? defaults.thumbnails
        let root = try container.decodeIfPresent(String.self, forKey: .deviceRoot) ?? defaults.deviceRoot
        deviceRoot = root.hasPrefix("/") ? root : defaults.deviceRoot
        fileCacheMegabytes = max(0, try container.decodeIfPresent(Int.self, forKey: .fileCacheMegabytes) ?? defaults.fileCacheMegabytes)
        readCacheMegabytes = max(0, try container.decodeIfPresent(Int.self, forKey: .readCacheMegabytes) ?? defaults.readCacheMegabytes)
        maxCachedItems = max(1000, try container.decodeIfPresent(Int.self, forKey: .maxCachedItems) ?? defaults.maxCachedItems)
    }

    var cacheConfiguration: CacheConfiguration {
        CacheConfiguration(chunkBudget: fileCacheMegabytes << 20, maxItems: maxCachedItems)
    }

    var exportOptions: NFSExportOptions {
        var options = NFSExportOptions()
        options.readOnly = readOnly
        options.readCacheSize = readCacheMegabytes << 20
        options.maxInodes = maxCachedItems
        return options
    }

    var mountOptions: NFSMount.Options {
        var options = NFSMount.Options()
        options.readOnly = readOnly
        options.browsable = browsable
        return options
    }
}

/// Keeps `DriveSettings` in `UserDefaults` as one JSON value.
public struct DriveSettingsStore: Sendable {
    public static let key = "driveSettings"

    public init() {}

    public func load(from defaults: UserDefaults = .standard) -> DriveSettings {
        guard let data = defaults.data(forKey: Self.key), let settings = try? JSONDecoder().decode(DriveSettings.self, from: data) else {
            return DriveSettings()
        }
        return settings
    }

    public func save(_ settings: DriveSettings, to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
