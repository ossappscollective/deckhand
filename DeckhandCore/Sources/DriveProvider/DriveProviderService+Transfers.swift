import DriveKit
import Foundation

/// Bytes that move: the whole file, a range of it, a thumbnail.
extension DriveProviderService {
    /// Reports how many bytes of `total` are in `destination` while `body` runs. The device layer has no progress callback, so the size
    /// of the file that is being written is read a few times a second.
    private func reportingProgress<T>(
        of destination: URL, total: UInt64, to report: (@Sendable (UInt64, UInt64) -> Void)?, _ body: () async throws -> T
    ) async throws -> T {
        guard let report else { return try await body() }
        let poller = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.uint64Value ?? 0
                report(min(size, total), total)
            }
        }
        defer { poller.cancel() }
        let result = try await body()
        report(total, total)
        return result
    }

    private func fileAttributes(_ identifier: String, for purpose: String) async throws -> (path: String, attributes: RemoteFileAttributes) {
        let path = try path(for: identifier)
        guard let attributes = try await device({ try await fileSystem.attributes(at: path) }), attributes.kind != .other else {
            throw ProviderError.noSuchItem(path)
        }
        switch attributes.kind {
        case .directory: throw ProviderError.isAFolder(path)
        case .symlink: throw ProviderError.unsupported("\(purpose) a link")
        default: return (path, attributes)
        }
    }

    private func sameContent(_ a: RemoteFileAttributes, _ b: RemoteFileAttributes) -> Bool {
        ProviderItemVersion(a).content == ProviderItemVersion(b).content
    }

    private func prepare(_ destination: URL) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
    }

    /// Copies the whole file to `destination` and returns the item as it was when it was copied. `version` is the one the system asked
    /// for: when `strictVersion` is set and the file is not that any more, the fetch fails instead of giving something else.
    public func fetchContents(
        _ identifier: String, version: ProviderItemVersion? = nil, strictVersion: Bool = false, to destination: URL,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> ProviderItem {
        var (path, attributes) = try await fileAttributes(identifier, for: "Opening")
        if strictVersion, let version, version.content != ProviderItemVersion(attributes).content {
            throw ProviderError.versionNoLongerAvailable
        }
        try prepare(destination)
        for attempt in 0..<2 {
            let before = attributes
            try await reportingProgress(of: destination, total: before.size, to: progress) {
                try await device { try await fileSystem.download(path, to: destination) }
            }
            guard let after = try await device({ try await fileSystem.attributes(at: path) }) else { throw ProviderError.noSuchItem(path) }
            if sameContent(before, after) { return makeItem(parent: ProviderPath.parent(of: path), name: ProviderPath.name(of: path),
                                                            entry: .init(attributes: after, linkTarget: nil)) }
            if strictVersion || attempt == 1 { throw ProviderError.versionNoLongerAvailable }
            attributes = after
        }
        throw ProviderError.failed("\(path) changed while it was copied")
    }

    /// Copies a range of a file into `destination` at the offsets it has in the file (the file is sparse around it).
    /// The range read can be larger than the one asked for (see `RangePlan`); the result says which it is.
    public func fetchPartialContents(
        _ identifier: String, version: ProviderItemVersion? = nil, strictVersion: Bool = false, location: UInt64, length: UInt64,
        alignment: UInt64, to destination: URL, progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws -> ProviderFetchedRange {
        let (path, attributes) = try await fileAttributes(identifier, for: "Opening")
        if strictVersion, let version, version.content != ProviderItemVersion(attributes).content {
            throw ProviderError.versionNoLongerAvailable
        }
        let plan = RangePlan.make(
            location: location, length: length, alignment: alignment, fileSize: attributes.size,
            minimumLength: configuration.minimumRangeLength, wholeFileThreshold: configuration.wholeFileThreshold)
        let parent = ProviderPath.parent(of: path)
        let name = ProviderPath.name(of: path)
        if plan.isWholeFile {
            let item = try await fetchContents(identifier, version: version, strictVersion: strictVersion, to: destination, progress: progress)
            return ProviderFetchedRange(item: item, location: 0, length: item.size, isWholeFile: true)
        }
        try prepare(destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw ProviderError.failed("Cannot create \(destination.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        do {
            try handle.truncate(atOffset: plan.end)
            var offset = plan.start
            while offset < plan.end {
                try Task.checkCancellation()
                let wanted = min(UInt64(configuration.readChunk), plan.end - offset)
                let data = try await device { try await fileSystem.read(path, offset: offset, length: Int(wanted)) }
                guard !data.isEmpty else { throw ProviderError.versionNoLongerAvailable }
                try handle.seek(toOffset: offset)
                try handle.write(contentsOf: data)
                offset += UInt64(data.count)
                progress?(min(offset - plan.start, plan.length), plan.length)
            }
        } catch let error as ProviderError {
            throw error
        } catch is CancellationError {
            throw ProviderError.cancelled
        } catch {
            throw ProviderError.failed(error.localizedDescription)
        }
        guard let after = try await device({ try await fileSystem.attributes(at: path) }) else { throw ProviderError.noSuchItem(path) }
        guard sameContent(attributes, after) else { throw ProviderError.versionNoLongerAvailable }
        let item = makeItem(parent: parent, name: name, entry: .init(attributes: after, linkTarget: nil))
        return ProviderFetchedRange(item: item, location: plan.start, length: plan.length, isWholeFile: false)
    }

    /// A thumbnail of a picture (JPEG, or PNG for one with transparency), at most `maxPixel` on its long side, or `nil` when the item
    /// is not a picture or none can be made without reading too much of it.
    public func thumbnail(_ identifier: String, maxPixel: Int) async throws -> Data? {
        let item = try await item(identifier)
        guard item.kind == .file else { return nil }
        return try await device {
            try await thumbnails.thumbnail(
                path: item.path, size: item.size, version: item.version.content, maxPixel: maxPixel, fileSystem: fileSystem)
        }
    }
}
