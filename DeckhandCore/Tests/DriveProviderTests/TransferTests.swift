import CoreGraphics
import DriveKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DriveProvider

// MARK: Whole files

@Test func aFileIsCopiedWhole() async throws {
    let content = patterned(100_000)
    let f = await Fixture.make { fs in await fs.addFile(dev("/Movies/clip.bin"), content) }
    let destination = temporaryURL("clip.bin")
    defer { try? FileManager.default.removeItem(at: destination) }
    let item = try await f.service.fetchContents(pid(dev("/Movies/clip.bin")), to: destination)
    #expect(try Data(contentsOf: destination) == content)
    #expect(item.size == 100_000)
    #expect(item.identifier == pid(dev("/Movies/clip.bin")))
    #expect(item.version == (try await f.service.item(item.identifier)).version)
}

@Test func aFetchReplacesWhatWasAtTheDestination() async throws {
    let f = await Fixture.make()
    let destination = try temporaryFile(Data("stale and longer than the new content".utf8))
    defer { try? FileManager.default.removeItem(at: destination) }
    _ = try await f.service.fetchContents(pid(dev("/notes.txt")), to: destination)
    #expect(try String(contentsOf: destination, encoding: .utf8) == "hello")
}

@Test func theProgressOfAFetchEndsComplete() async throws {
    let f = await Fixture.make()
    let seen = ProgressLog()
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    _ = try await f.service.fetchContents(pid(dev("/notes.txt")), to: destination) { done, total in seen.add(done, total) }
    #expect(seen.last?.0 == 5 && seen.last?.1 == 5)
}

@Test func onlyFilesCanBeFetched() async throws {
    let f = await Fixture.make { fs in await fs.addLink(dev("/ln"), to: "/x") }
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    await #expect(throws: ProviderError.isAFolder(dev("/DCIM"))) { _ = try await f.service.fetchContents(pid(dev("/DCIM")), to: destination) }
    await #expect(throws: ProviderError.noSuchItem(dev("/missing"))) { _ = try await f.service.fetchContents(pid(dev("/missing")), to: destination) }
    await #expect(throws: ProviderError.self) { _ = try await f.service.fetchContents(pid(dev("/ln")), to: destination) }
}

@Test func aStrictVersionThatIsGoneFailsTheFetch() async throws {
    let f = await Fixture.make()
    let before = try await f.service.item(pid(dev("/notes.txt"))).version
    await f.fs.overwrite(dev("/notes.txt"), Data("hello, again".utf8))
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    await #expect(throws: ProviderError.versionNoLongerAvailable) {
        _ = try await f.service.fetchContents(pid(dev("/notes.txt")), version: before, strictVersion: true, to: destination)
    }
    // Without the option the current version is given, and the item says which it is.
    let item = try await f.service.fetchContents(pid(dev("/notes.txt")), version: before, to: destination)
    #expect(item.size == 12)
    #expect(item.version != before)
    try? FileManager.default.removeItem(at: destination)
}

@Test func aFileThatChangesWhileItIsCopiedIsCopiedAgain() async throws {
    let f = await Fixture.make()
    let changed = Counter()
    await f.fs.setOnDownload { fs, path in
        if changed.value == 0 {
            changed.increment()
            await fs.overwrite(path, Data("second version".utf8))
        }
    }
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    let item = try await f.service.fetchContents(pid(dev("/notes.txt")), to: destination)
    #expect(item.size == 14)
    #expect(try String(contentsOf: destination, encoding: .utf8) == "second version")
    #expect(await f.fs.downloads.count == 2)
}

@Test func aFileThatKeepsChangingFails() async throws {
    let f = await Fixture.make()
    await f.fs.setOnDownload { fs, path in await fs.overwrite(path, Data(UUID().uuidString.utf8)) }
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    await #expect(throws: ProviderError.versionNoLongerAvailable) { _ = try await f.service.fetchContents(pid(dev("/notes.txt")), to: destination) }
}

// MARK: Ranges

private func bigFixture(size: Int = 10 << 20, configure: @escaping (inout DriveProviderService.Configuration) -> Void = { _ in })
    async -> (Fixture, Data)
{
    let content = patterned(size)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/Movies/big.mp4"), content) }, configure: {
        $0.wholeFileThreshold = 1 << 20
        $0.minimumRangeLength = 256 << 10
        $0.readChunk = 128 << 10
        configure(&$0)
    })
    return (f, content)
}

@Test func aRangeOfABigFileIsReadWithoutDownloadingTheFile() async throws {
    let (f, content) = await bigFixture()
    let destination = temporaryURL("big.mp4")
    defer { try? FileManager.default.removeItem(at: destination) }
    let location: UInt64 = 5 << 20 | 100
    let fetched = try await f.service.fetchPartialContents(
        pid(dev("/Movies/big.mp4")), location: location, length: 4096, alignment: 16384, to: destination)
    #expect(!fetched.isWholeFile)
    #expect(fetched.location % 16384 == 0)
    #expect(fetched.location <= location && fetched.location + fetched.length >= location + 4096)
    #expect(fetched.length >= 256 << 10)
    let written = try Data(contentsOf: destination)
    #expect(written.count >= Int(fetched.location + fetched.length))
    let range = Int(fetched.location)..<Int(fetched.location + fetched.length)
    #expect(written.subdata(in: range) == content.subdata(in: range))
    let reads = await f.fs.reads
    #expect(reads.map(\.length).reduce(0, +) == Int(fetched.length))
    #expect(await f.fs.downloads.isEmpty)
    #expect(fetched.item.size == UInt64(content.count))
}

@Test func theRangeAtTheEndOfAFileEndsWithTheFile() async throws {
    let size = (10 << 20) + 777
    let (f, content) = await bigFixture(size: size)
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    let fetched = try await f.service.fetchPartialContents(
        pid(dev("/Movies/big.mp4")), location: UInt64(size - 100), length: 100, alignment: 4096, to: destination)
    #expect(fetched.location + fetched.length == UInt64(size))
    let written = try Data(contentsOf: destination)
    #expect(written.count == size)
    #expect(written.suffix(100) == content.suffix(100))
}

@Test func aSmallFileIsFetchedWholeEvenForARange() async throws {
    let (f, content) = await bigFixture(size: 500_000)
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    let fetched = try await f.service.fetchPartialContents(
        pid(dev("/Movies/big.mp4")), location: 100, length: 10, alignment: 4096, to: destination)
    #expect(fetched.isWholeFile && fetched.location == 0 && fetched.length == 500_000)
    #expect(try Data(contentsOf: destination) == content)
    #expect(await f.fs.downloads.count == 1)
}

@Test func aRequestForTheWholeOfABigFileReadsAllOfIt() async throws {
    let (f, content) = await bigFixture(size: 3 << 20, configure: { $0.wholeFileThreshold = 1 << 10 })
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    let fetched = try await f.service.fetchPartialContents(
        pid(dev("/Movies/big.mp4")), location: 0, length: 3 << 20, alignment: 4096, to: destination)
    #expect(fetched.isWholeFile)
    #expect(try Data(contentsOf: destination) == content)
}

@Test func aRangeOfAFileThatChangedFails() async throws {
    let (f, _) = await bigFixture()
    let before = try await f.service.item(pid(dev("/Movies/big.mp4"))).version
    await f.fs.overwrite(dev("/Movies/big.mp4"), patterned(10 << 20))
    let destination = temporaryURL()
    defer { try? FileManager.default.removeItem(at: destination) }
    await #expect(throws: ProviderError.versionNoLongerAvailable) {
        _ = try await f.service.fetchPartialContents(
            pid(dev("/Movies/big.mp4")), version: before, strictVersion: true, location: 0, length: 10, alignment: 4096, to: destination)
    }
}

// MARK: Thumbnails

/// A picture with detail (so that it does not compress to nothing), as JPEG, optionally with the preview a camera embeds.
private func jpeg(width: Int, height: Int, embedPreview: Bool, type: UTType = .jpeg, alpha: Bool = false) -> Data {
    let info = alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!
    var random = SystemRandomNumberGenerator()
    for _ in 0..<300 {
        context.setFillColor(red: .random(in: 0...1, using: &random), green: .random(in: 0...1, using: &random),
                             blue: .random(in: 0...1, using: &random), alpha: 1)
        context.fill(CGRect(x: Int.random(in: 0..<width), y: Int.random(in: 0..<height), width: 160, height: 160))
    }
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
    var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    if embedPreview { options[kCGImageDestinationEmbedThumbnail] = true }
    CGImageDestinationAddImage(destination, context.makeImage()!, options as CFDictionary)
    CGImageDestinationFinalize(destination)
    return output as Data
}

private func dimensions(of data: Data) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return (width, height)
}

@Test func aSmallPictureGetsAThumbnailFromOneRead() async throws {
    let picture = jpeg(width: 800, height: 600, embedPreview: false)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/Pictures/small.jpg"), picture) },
                               configure: { $0.thumbnailHeadBytes = picture.count + 10 })
    let data = try #require(try await f.service.thumbnail(pid(dev("/Pictures/small.jpg")), maxPixel: 256))
    let (w, h) = try #require(dimensions(of: data))
    #expect(max(w, h) == 256)
    #expect(w > h)
    #expect(await f.fs.reads.count == 1)
}

@Test func theEmbeddedPreviewOfABigPhotoIsUsedWithoutReadingTheRest() async throws {
    let photo = jpeg(width: 3000, height: 2000, embedPreview: true)
    #expect(photo.count > 300_000)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/DCIM/Camera/photo.jpg"), photo) },
                               configure: { $0.thumbnailHeadBytes = 64 << 10 })
    let data = try #require(try await f.service.thumbnail(pid(dev("/DCIM/Camera/photo.jpg")), maxPixel: 128))
    #expect(dimensions(of: data) != nil)
    let reads = await f.fs.reads
    #expect(reads.count == 1)
    #expect(reads[0].length == 64 << 10)
}

@Test func aBigPhotoNeedingMoreThanThePreviewIsReadWholeWhenNotHuge() async throws {
    let photo = jpeg(width: 3000, height: 2000, embedPreview: true)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/DCIM/Camera/photo.jpg"), photo) },
                               configure: { $0.thumbnailHeadBytes = 64 << 10 })
    let data = try #require(try await f.service.thumbnail(pid(dev("/DCIM/Camera/photo.jpg")), maxPixel: 1024))
    let (w, h) = try #require(dimensions(of: data))
    #expect(max(w, h) == 1024)
    #expect(w > h)
    #expect(await f.fs.reads.map(\.length).reduce(0, +) == photo.count)
}

@Test func aHugePictureWithoutAPreviewGetsNoThumbnail() async throws {
    let photo = jpeg(width: 3000, height: 2000, embedPreview: false)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/DCIM/Camera/plain.jpg"), photo) },
                               configure: { $0.thumbnailHeadBytes = 32 << 10; $0.thumbnailMaximumFullBytes = 100_000 })
    #expect(try await f.service.thumbnail(pid(dev("/DCIM/Camera/plain.jpg")), maxPixel: 256) == nil)
    #expect(await f.fs.reads.map(\.length).reduce(0, +) == 32 << 10)
}

@Test func aPictureOfMoreThanTheMaximumPixelsIsNotDecoded() async throws {
    let picture = jpeg(width: 400, height: 300, embedPreview: false)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/Pictures/wide.jpg"), picture) },
                               configure: { $0.thumbnailMaximumSourcePixels = 400 * 300 - 1 })
    #expect(try await f.service.thumbnail(pid(dev("/Pictures/wide.jpg")), maxPixel: 128) == nil)
    let allowed = await Fixture.make(populate: { fs in await fs.addFile(dev("/Pictures/wide.jpg"), picture) },
                                     configure: { $0.thumbnailMaximumSourcePixels = 400 * 300 })
    #expect(try await allowed.service.thumbnail(pid(dev("/Pictures/wide.jpg")), maxPixel: 128) != nil)
}

@Test func theThumbnailOfAPictureWithTransparencyKeepsIt() async throws {
    let picture = jpeg(width: 400, height: 400, embedPreview: false, type: .png, alpha: true)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/Pictures/clear.png"), picture) })
    let data = try #require(try await f.service.thumbnail(pid(dev("/Pictures/clear.png")), maxPixel: 128))
    #expect(data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
}

@Test func thumbnailsAreCachedPerVersion() async throws {
    let picture = jpeg(width: 400, height: 300, embedPreview: false)
    let f = await Fixture.make(populate: { fs in await fs.addFile(dev("/Pictures/p.jpg"), picture) })
    let first = try #require(try await f.service.thumbnail(pid(dev("/Pictures/p.jpg")), maxPixel: 128))
    await f.fs.resetCounters()
    let second = try await f.service.thumbnail(pid(dev("/Pictures/p.jpg")), maxPixel: 128)
    #expect(second == first)
    #expect(await f.fs.reads.isEmpty)
    // Another size is another thumbnail, and a changed picture does not get the old one.
    #expect(try await f.service.thumbnail(pid(dev("/Pictures/p.jpg")), maxPixel: 64) != first)
    await f.fs.overwrite(dev("/Pictures/p.jpg"), jpeg(width: 300, height: 400, embedPreview: false))
    await f.fs.resetCounters()
    let changed = try #require(try await f.service.thumbnail(pid(dev("/Pictures/p.jpg")), maxPixel: 128))
    #expect(changed != first)
    #expect(!(await f.fs.reads.isEmpty))
}

@Test func whatIsNotAPictureGetsNoThumbnailAndNoRead() async throws {
    let f = await Fixture.make()
    #expect(try await f.service.thumbnail(pid(dev("/notes.txt")), maxPixel: 128) == nil)
    #expect(try await f.service.thumbnail(pid(dev("/DCIM")), maxPixel: 128) == nil)
    await f.fs.addFile(dev("/broken.jpg"), text: "this is not a picture")
    #expect(try await f.service.thumbnail(pid(dev("/broken.jpg")), maxPixel: 128) == nil)
    #expect(await f.fs.reads.map(\.path) == [dev("/broken.jpg")])
}

final class ProgressLog: @unchecked Sendable {
    // Written from the poller task, read by the test: a lock guards the list.
    private let lock = NSLock()
    private var values: [(UInt64, UInt64)] = []
    func add(_ done: UInt64, _ total: UInt64) { lock.lock(); values.append((done, total)); lock.unlock() }
    var last: (UInt64, UInt64)? { lock.lock(); defer { lock.unlock() }; return values.last }
}
