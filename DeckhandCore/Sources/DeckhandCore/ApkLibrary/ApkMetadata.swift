import Foundation

/// What an Android build says about itself: the name, version and icon the library shows, and the package name that tells
/// whether a device already has it.
public struct ApkMetadata: Equatable, Sendable {
    public var packageName: String
    public var label: String?
    public var versionName: String?
    public var versionCode: Int?
    /// Where the icon is inside the archive the metadata was read from.
    public var iconPath: String?

    public init(packageName: String, label: String? = nil, versionName: String? = nil, versionCode: Int? = nil,
                iconPath: String? = nil) {
        self.packageName = packageName
        self.label = label
        self.versionName = versionName
        self.versionCode = versionCode
        self.iconPath = iconPath
    }
}

extension ApkMetadata {
    /// Reads the output of `aapt2 dump badging`.
    static func parseBadging(_ output: String) -> ApkMetadata? {
        var metadata: ApkMetadata?
        var icons: [Int: String] = [:]
        var label: String?
        for line in output.split(whereSeparator: \.isNewline) {
            if metadata == nil, let package = line.firstMatch(of: /^package: name='([^']+)'/) {
                metadata = ApkMetadata(packageName: String(package.1))
                metadata?.versionCode = line.firstMatch(of: /versionCode='(\d+)'/).flatMap { Int($0.1) }
                metadata?.versionName = line.firstMatch(of: /versionName='([^']*)'/).map { String($0.1) }.flatMap { $0.isEmpty ? nil : $0 }
            } else if label == nil, let match = line.firstMatch(of: /^application-label:'(.*)'$/) {
                label = String(match.1).replacing("\\'", with: "'")
            } else if let match = line.firstMatch(of: /^application-icon-(\d+):'(.*)'$/), let density = Int(match.1) {
                icons[density] = String(match.2)
            }
        }
        guard var found = metadata else { return nil }
        found.label = label.flatMap { $0.isEmpty ? nil : $0 }
        // the sharpest icon that is a picture: an adaptive icon is an XML that only Android can draw
        found.iconPath = icons.sorted { $0.key > $1.key }.map(\.value).first { Self.isPicture($0) }
        return found
    }

    /// Reads the `info.json` of an `.apkm` or the `manifest.json` of an `.xapk`. Both are made by hand by different tools, so
    /// the names of the fields vary.
    static func parseBundleManifest(_ data: Data) -> ApkMetadata? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func text(_ keys: String...) -> String? {
            keys.lazy.compactMap { json[$0] as? String }.first { !$0.isEmpty }
        }
        func number(_ keys: String...) -> Int? {
            keys.lazy.compactMap { key -> Int? in
                if let value = json[key] as? Int { return value }
                return (json[key] as? String).flatMap { Int($0) }
            }.first
        }
        guard let package = text("pname", "package_name") else { return nil }
        return ApkMetadata(packageName: package, label: text("app_name", "name"),
                           versionName: text("release_version", "version_name"),
                           versionCode: number("versioncode", "version_code"), iconPath: text("icon"))
    }

    static func isPicture(_ path: String) -> Bool {
        ["png", "webp", "jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased())
    }

    /// The best launcher icon among the files of an APK, for when the manifest names only an adaptive (XML) one.
    static func bestIcon(in entries: [String]) -> String? {
        // longest name first: "xxxhdpi" contains "xhdpi" and "hdpi"
        let densities = [("xxxhdpi", 5), ("xxhdpi", 4), ("xhdpi", 3), ("hdpi", 2), ("mdpi", 1), ("ldpi", 0)]
        func score(_ entry: String) -> Int? {
            guard let match = entry.firstMatch(of: /^res\/(?:mipmap|drawable)([^\/]*)\/([^\/]+)\.(?:png|webp)$/) else { return nil }
            let name = String(match.2).lowercased()
            guard name.hasPrefix("ic_launcher") || name.hasPrefix("app_icon") || name == "icon" || name == "ic_app" else { return nil }
            // the plain icon over the round one, and both over the layers of an adaptive icon
            var value = 0
            if name.contains("foreground") || name.contains("background") || name.contains("monochrome") { value -= 100 }
            if name.contains("round") { value -= 10 }
            let folder = String(match.1).lowercased()
            value += densities.first { folder.contains($0.0) }?.1 ?? 2
            return value
        }
        return entries.compactMap { entry in score(entry).map { (entry, $0) } }.max { $0.1 < $1.1 }?.0
    }
}
