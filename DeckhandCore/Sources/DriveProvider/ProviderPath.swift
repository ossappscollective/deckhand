import Foundation

/// Device paths are absolute and use `/`. These helpers keep every path the provider handles in one normal form.
enum ProviderPath {
    /// Collapses `//`, `.` and `..` (a path cannot climb above `/`).
    static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func name(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func child(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }

    /// Whether `path` is `root` or below it.
    static func contains(_ root: String, _ path: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }

    /// `path` with the leading `from` swapped for `to`, or `nil` when `path` is not `from` or below it.
    static func replacingPrefix(_ path: String, from: String, to: String) -> String? {
        if path == from { return to }
        guard path.hasPrefix(from == "/" ? "/" : from + "/") else { return nil }
        let rest = path.dropFirst(from == "/" ? 0 : from.count)
        return to == "/" ? String(rest) : to + rest
    }

    static func depth(_ path: String) -> Int {
        path.split(separator: "/", omittingEmptySubsequences: true).count
    }

    /// A name a new item may have: no separator, not empty, not `.` or `..`.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }
}
