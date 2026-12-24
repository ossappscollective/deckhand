import DriveKit
import Foundation

/// The commands a device runs for what the sync protocol cannot do. Every path goes through `quote`, so a name with
/// spaces, quotes, `$`, backticks, newlines or any other character is one argument and nothing else.
enum ShellCommands {
    /// Wraps text in single quotes, the one quoting in which the shell reads nothing but the closing quote specially.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func makeDirectory(_ path: String) -> String { "mkdir \(quote(path))" }

    static func removeFile(_ path: String) -> String { "rm \(quote(path))" }

    static func removeDirectory(_ path: String) -> String { "rmdir \(quote(path))" }

    static func removeFileIfThere(_ path: String) -> String { "rm -f \(quote(path))" }

    /// `-f` so an existing file is replaced, the way `rename` does.
    static func move(_ path: String, to destination: String) -> String { "mv -f \(quote(path)) \(quote(destination))" }

    static func readLink(_ path: String) -> String { "readlink \(quote(path))" }

    static func permissions(_ path: String, _ permissions: UInt16) -> String {
        "chmod \(String(permissions & 0o7777, radix: 8)) \(quote(path))"
    }

    /// `-c` so a missing file is not created (the caller checks that it is there). `touch -d` takes `YYYY-MM-DDThh:mm:SS` and a zone; `Z` is UTC, so the device's own time zone does not matter.
    static func setModified(_ path: String, to date: Date) -> String {
        "touch -c -m -d \(timestamp(date)) \(quote(path))"
    }

    static func timestamp(_ date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970.rounded(.down))
        var parts = tm()
        gmtime_r(&seconds, &parts)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1, Int(parts.tm_mday),
                      Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec))
    }

    /// `df` with kilobyte blocks: the same first four columns on Android's toybox as everywhere else.
    static func usage(_ path: String) -> String { "df -k \(quote(path))" }

    /// A ranged read that works with any `dd`: whole blocks, counted in blocks, so no option beyond `bs`, `skip` and `count`.
    static func readBlocks(_ path: String, blockSize: Int, skipBlocks: UInt64, count: Int) -> String {
        "dd if=\(quote(path)) bs=\(blockSize) skip=\(skipBlocks) count=\(count)"
    }

    /// Opens a folder the way a listing does, and prints nothing: the way to tell an empty folder from one the shell may not read
    /// (adbd answers a listing of both with no entries).
    static func openFolder(_ path: String) -> String { "ls -A \(quote(path.hasSuffix("/") ? path : path + "/")) >/dev/null" }

    /// A file from this size on has a size that does not fit the 32 bits of the first version of the sync protocol.
    static let sizeOfFirstVersionLimit: UInt64 = 1 << 32

    /// The real size of the files of 4 GiB or more among `path` and (with `depth` 1) its children, as `wc -c` counts them
    /// (the size of a file, without reading it). The first version of `STAT` and `LIST` give a size modulo 2^32.
    static func largeFiles(_ path: String, depth: Int) -> String {
        "find \(quote(path)) -maxdepth \(depth) -type f -size +\(sizeOfFirstVersionLimit - 1)c -exec wc -c {} +"
    }

    /// The lines of `largeFiles`: a count and a path. A path that holds a line break, and the `total` line, are not understood and left out.
    static func parseLargeFiles(_ output: String) -> [String: UInt64] {
        var sizes: [String: UInt64] = [:]
        for line in output.split(separator: "\n") {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard let space = trimmed.firstIndex(of: " "), let size = UInt64(trimmed[..<space]) else { continue }
            let path = String(trimmed[trimmed.index(after: space)...])
            if path.hasPrefix("/") { sizes[path] = size }
        }
        return sizes
    }

    /// The columns of the last line of `df -k`: total and available kilobytes.
    static func parseUsage(_ output: String) -> RemoteVolumeUsage? {
        guard let line = output.split(whereSeparator: \.isNewline).last else { return nil }
        let columns = line.split(separator: " ", omittingEmptySubsequences: true)
        guard columns.count >= 4, let total = UInt64(columns[1]), let free = UInt64(columns[3]) else { return nil }
        return RemoteVolumeUsage(totalBytes: total * 1024, freeBytes: free * 1024)
    }
}
