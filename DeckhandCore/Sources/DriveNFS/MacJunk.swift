import Foundation

/// The files macOS writes on every volume it mounts. They never reach the device and are never listed from it: the export
/// keeps the ones a client creates in memory (an overlay on the directory they are in) and forgets them when it stops.
///
/// A name is junk when it is one of `exactNames` or starts with one of `prefixes`.
public enum MacJunk {
    public static let exactNames: Set<String> = [
        // Finder
        ".DS_Store", ".localized", ".hidden", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent", ".apdisk",
        // Spotlight, Time Machine, the file system event log, the Trash
        ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100", ".PKInstallSandboxManager",
        ".metadata_never_index", ".metadata_never_index_unless_rootfs", ".metadata_direct_scope_only",
        // Quick Look and thumbnails
        ".ql_disablethumbnails", ".ql_disablecache",
    ]

    /// `._name` is AppleDouble (the resource fork and Finder info of `name`), `.nfs.xxx` is what the NFS client renames a file
    /// to when it is removed while still open.
    public static let prefixes: [String] = ["._", ".nfs."]

    /// The empty file that tells Spotlight not to index a volume.
    public static let neverIndexName = ".metadata_never_index"

    public static func isJunk(_ name: String) -> Bool {
        if exactNames.contains(name) { return true }
        for prefix in prefixes where name.hasPrefix(prefix) { return true }
        return false
    }

    /// The name the kernel's NFS client gives a file it removes while it is open: `.nfs.` and two groups of hex digits (`.nfs.0001.0002`).
    /// A name the user chose that only starts with `.nfs.` is not one: treating it as one would hide the file and delete it from the
    /// device when the server stops.
    static func isSillyRename(_ name: String) -> Bool {
        guard name.hasPrefix(".nfs.") else { return false }
        let groups = name.dropFirst(5).split(separator: ".", omittingEmptySubsequences: false)
        return groups.count == 2 && groups.allSatisfy { group in
            (1...16).contains(group.utf8.count) && group.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) || ($0 >= 65 && $0 <= 70) }
        }
    }
}
