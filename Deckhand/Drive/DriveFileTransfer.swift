import Foundation

/// Moves file content between the open files the extension passes (see `DriveServing`) and files of Deckhand's own.
/// The device layer works with URLs, so a transfer goes through a temporary file, which costs a copy on the Mac's disk (fast next to
/// the device's link) and keeps Deckhand out of the extension's container.
nonisolated enum DriveFileTransfer {
    private static let chunk = 1 << 20
    private static let prefix = "deckhand-drive-"

    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString)
    }

    /// Writes bytes `range` of the file at `source` into `destination`, at the same offsets (all of it when `range` is `nil`).
    /// The destination is made at least as long as the end of the range, which leaves the bytes before it as a hole.
    static func copy(_ source: URL, to destination: FileHandle, range: Range<UInt64>?) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let start = range?.lowerBound ?? 0
        var remaining = range.map { $0.upperBound - $0.lowerBound } ?? UInt64.max
        if let range { try destination.truncate(atOffset: range.upperBound) }
        try input.seek(toOffset: start)
        try destination.seek(toOffset: start)
        while remaining > 0 {
            let wanted = Int(min(UInt64(chunk), remaining))
            guard let data = try input.read(upToCount: wanted), !data.isEmpty else { break }
            try destination.write(contentsOf: data)
            remaining -= UInt64(data.count)
        }
        try destination.synchronize()
    }

    /// Copies what `source` holds, from its start, into a new file at `destination`.
    static func copy(_ source: FileHandle, to destination: URL) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try source.seek(toOffset: 0)
        while let data = try source.read(upToCount: chunk), !data.isEmpty {
            try output.write(contentsOf: data)
        }
    }

    /// Removes what a run that was killed left in the temporary folder.
    static func removeStaleFiles(olderThan age: TimeInterval = 3600) {
        let directory = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(prefix) {
            let url = directory.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
            if let modified, Date().timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: url) }
        }
    }
}
