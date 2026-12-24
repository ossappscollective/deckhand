import Foundation

/// Where a device's drive is mounted: a folder named after the device, in a base folder.
public enum DriveMountPoints {
    /// Folders that a reboot or a cleaner empties, or that belong to something else: nothing is mounted in or under them.
    static let forbiddenFolders = ["/private/tmp", "/tmp", "/private/var/tmp", "/var/tmp"]

    /// A device name as the name of a folder: no `/` or `:` (Finder shows `:` as `/`), no control characters, no leading dot (the
    /// folder would be hidden), and not so long that a file system refuses it.
    public static func folderName(for deviceName: String) -> String {
        var cleaned = ""
        for scalar in deviceName.unicodeScalars {
            switch scalar {
            case "/", ":": cleaned.unicodeScalars.append("-")
            case _ where scalar.value < 0x20 || scalar.value == 0x7f: cleaned.unicodeScalars.append(" ")
            default: cleaned.unicodeScalars.append(scalar)
            }
        }
        cleaned = cleaned.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = String(cleaned.prefix(64)).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Android" : cleaned
    }

    /// `..` and `//` resolved, no trailing `/`. Links are not followed, so this is only text.
    public static func normalize(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    public static func isForbidden(_ path: String) -> Bool {
        let path = normalize(path)
        if path == "/" { return true }
        return forbiddenFolders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Whether `path` is `folder` or inside it.
    public static func isInside(_ path: String, folder: String) -> Bool {
        let path = normalize(path).lowercased(), folder = normalize(folder).lowercased()
        return path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// The same place, whatever the case and the form of the accents (the volumes of a Mac are not case sensitive, and the system
    /// reports a mount point the way the file system stores it).
    public static func same(_ a: String, _ b: String) -> Bool {
        normalize(a).precomposedStringWithCanonicalMapping.lowercased() == normalize(b).precomposedStringWithCanonicalMapping.lowercased()
    }

    /// The base folder to use: the settings' one, or the folder in the home folder when this user cannot make folders in it. Always the
    /// real place (links resolved): the system names a mount point that way, so a mount in a folder reached through a link would not be
    /// found again in its mount table.
    public static func baseFolder(for settings: DriveSettings, folders: any DriveFolders) throws -> String {
        let wanted = normalize(folders.canonicalPath(normalize(settings.baseFolder)))
        let fallback = normalize(folders.canonicalPath(normalize(DriveSettings.fallbackBaseFolder)))
        if !isForbidden(wanted), folders.canCreateFolders(in: wanted) { return wanted }
        guard !isForbidden(fallback), folders.canCreateFolders(in: fallback) else { throw DriveMountError.invalidBaseFolder(wanted) }
        return fallback
    }

    /// A mount point for `deviceName`: `base/Name`, or `base/Name 2` when that is taken. `reserved` are the mount points of drives
    /// that are up or coming up, `mounted` the mounts the system has. Never a place that exists and has something in it, that is a
    /// mount, or that is in or around another mount.
    public static func choose(deviceName: String, base: String, reserved: [String], mounted: [String],
                              folders: any DriveFolders) throws -> String {
        let base = normalize(base)
        guard !isForbidden(base) else { throw DriveMountError.invalidBaseFolder(base) }
        let others = reserved + mounted
        // a base inside a drive would put one drive in another
        if others.contains(where: { isInside(base, folder: $0) }) { throw DriveMountError.invalidBaseFolder(base) }
        let name = folderName(for: deviceName)
        for number in 1...200 {
            let candidate = base == "/" ? "/" + (number == 1 ? name : "\(name) \(number)") : base + "/" + (number == 1 ? name : "\(name) \(number)")
            if others.contains(where: { isInside(candidate, folder: $0) || isInside($0, folder: candidate) }) { continue }
            switch folders.state(of: candidate) {
            case .missing, .emptyFolder: return candidate
            case .occupied: continue
            }
        }
        throw DriveMountError.mountPointUnavailable(base + "/" + name)
    }
}
