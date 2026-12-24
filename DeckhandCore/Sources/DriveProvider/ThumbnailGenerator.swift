import CoreGraphics
import DriveKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Thumbnails of pictures on the device, made without downloading them.
///
/// A photo on a phone is 3 to 10 MB and Finder asks for dozens of thumbnails at once. Most JPEGs carry a small preview in their first
/// bytes (the EXIF thumbnail), so the head of the file is read first and used when it holds a preview that is big enough. Only when it
/// does not, and the file is not large, is the rest read and the picture scaled down. A file that is large and has no preview gets no
/// thumbnail (Finder shows the icon), because reading it would cost more than the thumbnail is worth. Results are kept in a small
/// cache, keyed by the content version so that a changed picture is not served stale.
actor ThumbnailGenerator {
    struct Configuration: Sendable {
        /// How much of the start of a file is read to look for a preview.
        var headBytes = 192 << 10
        /// The largest file that is read whole when it has no usable preview.
        var maximumFullBytes: UInt64 = 16 << 20
        var cacheBytes = 24 << 20
        var cacheEntries = 400
        var maximumPixels = 1024
        /// The most pixels (width times height) of a picture that is decoded. A few kilobytes of PNG or JPEG can hold a picture of
        /// gigabytes once decoded, and Finder asks for the thumbnails of whatever a folder holds.
        var maximumSourcePixels = 100_000_000
    }

    private struct Key: Hashable {
        var path: String
        var version: Data
        var pixels: Int
    }

    private let configuration: Configuration
    private var cache: [Key: Data] = [:]
    private var recency: [Key] = []
    private var cachedBytes = 0
    private(set) var headReads = 0
    private(set) var fullReads = 0

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    static let extensions: Set<String> = ["jpg", "jpeg", "jpe", "png", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff", "dng", "avif"]

    static func supports(name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }

    func thumbnail(path: String, size: UInt64, version: Data, maxPixel: Int, fileSystem: any DeviceFileSystem) async throws -> Data? {
        guard size > 0, Self.supports(name: ProviderPath.name(of: path)) else { return nil }
        let pixels = min(max(maxPixel, 32), configuration.maximumPixels)
        let key = Key(path: path, version: version, pixels: pixels)
        if let hit = cache[key] {
            touch(key)
            return hit
        }
        headReads += 1
        let head = try await fileSystem.read(path, offset: 0, length: Int(min(UInt64(configuration.headBytes), size)))
        guard !head.isEmpty else { return nil }
        var result: Data?
        if UInt64(head.count) >= size {
            result = Self.render(head, isComplete: true, pixels: pixels, previewOnly: false, maximumSourcePixels: configuration.maximumSourcePixels)?.data
        } else {
            let preview = Self.render(head, isComplete: false, pixels: pixels, previewOnly: true, maximumSourcePixels: configuration.maximumSourcePixels)
            if let preview, preview.side * 2 >= pixels {
                result = preview.data
            } else if size <= configuration.maximumFullBytes {
                fullReads += 1
                let whole = try await readAll(path, size: size, head: head, fileSystem: fileSystem)
                result = Self.render(whole, isComplete: true, pixels: pixels, previewOnly: false, maximumSourcePixels: configuration.maximumSourcePixels)?.data
                    ?? preview?.data
            } else {
                result = preview?.data
            }
        }
        if let result { insert(result, for: key) }
        return result
    }

    private func readAll(_ path: String, size: UInt64, head: Data, fileSystem: any DeviceFileSystem) async throws -> Data {
        var whole = head
        while UInt64(whole.count) < size {
            let chunk = try await fileSystem.read(path, offset: UInt64(whole.count), length: Int(min(size - UInt64(whole.count), 8 << 20)))
            if chunk.isEmpty { break }
            whole.append(chunk)
        }
        return whole
    }

    /// The picture (or only its embedded preview) scaled to fit `pixels`, encoded as JPEG, or PNG when it has transparency. A picture
    /// of more than `maximumSourcePixels` (or one that does not say its size) is not decoded: `nil`. The embedded preview is small
    /// whatever the picture is, so it is read without that check.
    static func render(_ data: Data, isComplete: Bool, pixels: Int, previewOnly: Bool, maximumSourcePixels: Int) -> (data: Data, side: Int)? {
        let source = CGImageSourceCreateIncremental(nil)
        CGImageSourceUpdateData(source, data as CFData, isComplete)
        if !previewOnly {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0 else { return nil }
            let (area, overflow) = width.multipliedReportingOverflow(by: height)
            guard !overflow, area <= maximumSourcePixels else { return nil }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: !previewOnly,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        let output = NSMutableData()
        let type = hasAlpha ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, max(image.width, image.height))
    }

    private func touch(_ key: Key) {
        if let index = recency.firstIndex(of: key) { recency.remove(at: index) }
        recency.append(key)
    }

    private func insert(_ data: Data, for key: Key) {
        guard data.count <= configuration.cacheBytes / 2 else { return }
        if let old = cache[key] { cachedBytes -= old.count }
        cache[key] = data
        cachedBytes += data.count
        touch(key)
        while cache.count > configuration.cacheEntries || cachedBytes > configuration.cacheBytes, let oldest = recency.first {
            recency.removeFirst()
            if let removed = cache.removeValue(forKey: oldest) { cachedBytes -= removed.count }
        }
    }
}
