@testable import DriveKit
import Foundation
import Testing

private struct Fixture {
    let device = MemoryDevice()
    let clock = TestClock()
    let cache: CachedDeviceFileSystem

    init(itemTTL: TimeInterval = 3, directoryTTL: TimeInterval = 3, directoryMaxAge: TimeInterval = 15, chunkSize: Int = 1024,
         budget: Int = 64 * 1024, readAhead: Int = 1, siblingRefreshLimit: Int = 2000,
         wallClock: @escaping @Sendable () -> Date = { Date() }) {
        let clock = self.clock
        cache = CachedDeviceFileSystem(device, configuration: CacheConfiguration(
            itemTTL: itemTTL, directoryTTL: directoryTTL, directoryMaxAge: directoryMaxAge, chunkSize: chunkSize, chunkBudget: budget,
            readAheadChunks: readAhead, siblingRefreshLimit: siblingRefreshLimit, clock: { clock.now }, wallClock: wallClock))
    }
}

private func bytes(_ count: Int, seed: Int = 0) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8 &+ seed) }) }

private func tempFile(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dh-cache-\(UUID().uuidString.prefix(8))")
    try data.write(to: url)
    return url
}

// MARK: attributes and listings

@Test func oneListingAnswersTheStatOfEveryChild() async throws {
    let f = Fixture()
    for index in 0..<50 { await f.device.addFile("/d/file\(index)", bytes(10 + index)) }
    let entries = try await f.cache.list("/d")
    #expect(entries.count == 50)
    for index in 0..<50 {
        let attributes = try await f.cache.attributes(at: "/d/file\(index)")
        #expect(attributes?.size == UInt64(10 + index))
    }
    #expect(await f.device.count("list") == 1)
    #expect(await f.device.count("attributes") == 0)
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("list") == 1)
}

@Test func aNameMissingFromAFreshListingIsMissingWithoutAsking() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.list("/d")
    #expect(try await f.cache.attributes(at: "/d/ghost") == nil)
    #expect(try await f.cache.attributes(at: "/d/ghost") == nil)
    #expect(await f.device.count("attributes") == 0)
}

@Test func missingNamesAreRememberedForAWhile() async throws {
    let f = Fixture()
    #expect(try await f.cache.attributes(at: "/nothing") == nil)
    #expect(try await f.cache.attributes(at: "/nothing") == nil)
    #expect(await f.device.count("attributes") == 1)
    f.clock.advance(3.1)
    #expect(try await f.cache.attributes(at: "/nothing") == nil)
    #expect(await f.device.count("attributes") == 2)
    // when it shows up, it is seen after the time is up (and at once when it was made through the cache)
    await f.device.addFile("/nothing", bytes(5))
    #expect(try await f.cache.attributes(at: "/nothing") == nil)
    f.clock.advance(3.1)
    #expect(try await f.cache.attributes(at: "/nothing")?.size == 5)
}

@Test func attributesAreBelievedForTheTTLAndThenAskedAgain() async throws {
    let f = Fixture(itemTTL: 3)
    await f.device.addFile("/f", bytes(10))
    for _ in 0..<5 { _ = try await f.cache.attributes(at: "/f") }
    #expect(await f.device.count("attributes") == 1)
    f.clock.advance(2.9)
    _ = try await f.cache.attributes(at: "/f")
    #expect(await f.device.count("attributes") == 1)
    f.clock.advance(0.2)
    _ = try await f.cache.attributes(at: "/f")
    #expect(await f.device.count("attributes") == 2)
}

@Test func aTrailingSlashIsTheSamePath() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.list("/d/")
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("list") == 1)
    #expect(try await f.cache.attributes(at: "/d/")?.kind == .directory)
}

@Test func errorsPassThroughAndAreNotRemembered() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    await f.device.fail(["list"])
    await #expect(throws: DeviceFileSystemError.failed("list failed")) { try await f.cache.list("/d") }
    await f.device.fail([])
    #expect(try await f.cache.list("/d").count == 1)
    await #expect(throws: DeviceFileSystemError.notFound("/nope")) { try await f.cache.list("/nope") }
}

@Test func concurrentIdenticalRequestsShareOneCallToTheDevice() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(5000))
    await f.device.hold(["attributes", "list", "read"])
    let cache = f.cache
    async let lists = withTaskGroup(of: Int.self) { group in
        for _ in 0..<10 { group.addTask { (try? await cache.list("/d").count) ?? -1 } }
        var all: [Int] = []
        for await value in group { all.append(value) }
        return all
    }
    async let stats = withTaskGroup(of: UInt64?.self) { group in
        for _ in 0..<10 { group.addTask { try? await cache.attributes(at: "/other")?.size } }
        var all: [UInt64?] = []
        for await value in group { all.append(value) }
        return all
    }
    try await Task.sleep(for: .milliseconds(200))
    await f.device.release()
    let (listed, statted) = await (lists, stats)
    #expect(listed == Array(repeating: 1, count: 10))
    #expect(statted.count == 10)
    #expect(await f.device.count("list") == 1)
    #expect(await f.device.count("attributes") == 1)

    // ten readers of the same piece
    await f.device.resetCounts()
    await f.device.hold(["read"])
    async let reads = withTaskGroup(of: Data.self) { group in
        for _ in 0..<10 { group.addTask { (try? await cache.read("/d/a", offset: 100, length: 200)) ?? Data() } }
        var all: [Data] = []
        for await value in group { all.append(value) }
        return all
    }
    try await Task.sleep(for: .milliseconds(200))
    await f.device.release()
    let results = await reads
    #expect(results.allSatisfy { $0 == bytes(5000).subdata(in: 100..<300) })
    #expect(await f.device.reads.count == 1)
}

// MARK: directory revalidation

@Test func aDueListingIsRenewedWhenTheFolderHasNotChanged() async throws {
    let f = Fixture(directoryTTL: 3, directoryMaxAge: 15)
    await f.device.addFile("/d/a", bytes(1))
    await f.device.addDirectory("/d")
    _ = try await f.cache.attributes(at: "/d")      // as Finder does before it opens a folder
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    let entries = try await f.cache.list("/d")
    #expect(entries.map(\.name) == ["a"])
    #expect(await f.device.count("list") == 1)
    #expect(await f.device.count("attributes") == 2)   // the folder, looked at again
    // renewed: believed for another TTL without any call
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("attributes") == 2)
    #expect(await f.device.count("list") == 1)
}

@Test func aFolderChangedInTheSecondOfItsListingIsNotRenewedAsUnchanged() async throws {
    // the folder's modification time has whole seconds: a file that arrives in the second of the listing leaves it as it was
    let moment = Date(timeIntervalSince1970: 1_700_000_001.5)
    let f = Fixture(wallClock: { moment })
    await f.device.addFile("/d/a", bytes(1))        // the folder's time is 1_700_000_001
    _ = try await f.cache.attributes(at: "/d")
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    #expect(try await f.cache.list("/d").map(\.name) == ["a"])
    // not believed on: the folder was listed again
    #expect(await f.device.count("list") == 2)
}

@Test func aFolderThatSettledBeforeItsListingIsStillRenewed() async throws {
    let f = Fixture(wallClock: { Date(timeIntervalSince1970: 1_700_000_100) })
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.attributes(at: "/d")
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    #expect(try await f.cache.list("/d").map(\.name) == ["a"])
    #expect(await f.device.count("list") == 1)
}

@Test func aDueListingIsReadAgainWhenTheFolderChanged() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.attributes(at: "/d")
    _ = try await f.cache.list("/d")
    await f.device.addFile("/d/b", bytes(2))        // someone else adds a file: the folder's time moves
    f.clock.advance(3.5)
    #expect(try await f.cache.list("/d").map(\.name) == ["a", "b"])
    #expect(await f.device.count("list") == 2)
}

@Test func aListingIsNeverRenewedPastItsMaximumAge() async throws {
    let f = Fixture(directoryTTL: 3, directoryMaxAge: 10)
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.attributes(at: "/d")
    _ = try await f.cache.list("/d")
    for _ in 0..<3 {
        f.clock.advance(3.5)
        _ = try await f.cache.list("/d")
    }
    // 10.5 s on: past the limit, so the folder is listed again
    #expect(await f.device.count("list") == 2)
}

@Test func whenOneItemIsDueTheFolderIsListedAgainInsteadOfEverySibling() async throws {
    let f = Fixture(itemTTL: 3, directoryTTL: 3, directoryMaxAge: 0)
    for index in 0..<100 { await f.device.addFile("/d/f\(index)", bytes(index + 1)) }
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    #expect(try await f.cache.attributes(at: "/d/f7")?.size == 8)
    for index in 0..<100 { #expect(try await f.cache.attributes(at: "/d/f\(index)")?.size == UInt64(index + 1)) }
    #expect(await f.device.count("list") == 2)
    #expect(await f.device.count("attributes") == 0)
}

@Test func aBigFolderIsAskedAboutOneItemAtATime() async throws {
    let f = Fixture(itemTTL: 3, directoryTTL: 3, directoryMaxAge: 0, siblingRefreshLimit: 10)
    for index in 0..<50 { await f.device.addFile("/d/f\(index)", bytes(index + 1)) }
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    #expect(try await f.cache.attributes(at: "/d/f7")?.size == 8)
    #expect(await f.device.count("list") == 1)
    #expect(await f.device.count("attributes") == 1)
}

@Test func refreshSaysWhetherAFolderChanged() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    #expect(try await f.cache.refresh("/d") == true)        // nothing was known
    #expect(try await f.cache.refresh("/d") == false)
    await f.device.change("/d/a", bytes(2), modified: Date(timeIntervalSince1970: 1_700_000_100))
    #expect(try await f.cache.refresh("/d") == true)        // an entry changed
    await f.device.addFile("/d/b", bytes(1))
    #expect(try await f.cache.refresh("/d") == true)        // an entry came
    await f.device.delete("/d/b")
    #expect(try await f.cache.refresh("/d") == true)
    #expect(try await f.cache.refresh("/d") == false)
    #expect(await f.device.count("list") == 6)
}

// MARK: changes go through and forget

@Test func everyChangeForgetsTheItemAndItsFolder() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a.txt", bytes(10))
    await f.device.addFile("/d/b.txt", bytes(20))
    await f.device.addDirectory("/d/sub")
    await f.device.addFile("/d/sub/inner.txt", bytes(5))
    let cache = f.cache

    func warm() async throws {
        _ = try await cache.list("/d")
        _ = try await cache.list("/d/sub")
        for path in ["/d/a.txt", "/d/b.txt", "/d/new.txt", "/d/sub/inner.txt", "/d/sub", "/d"] { _ = try await cache.attributes(at: path) }
    }

    // upload: the new name is seen at once, in the item and in the folder
    try await warm()
    #expect(try await cache.attributes(at: "/d/new.txt") == nil)
    let source = try tempFile(bytes(33))
    defer { try? FileManager.default.removeItem(at: source) }
    try await cache.upload(from: source, to: "/d/new.txt", permissions: 0o600, modified: nil)
    #expect(try await cache.attributes(at: "/d/new.txt")?.size == 33)
    #expect(try await cache.attributes(at: "/d/new.txt")?.permissions == 0o600)
    #expect(try await cache.list("/d").map(\.name).contains("new.txt"))

    // makeDirectory
    try await warm()
    try await cache.makeDirectory("/d/made")
    #expect(try await cache.attributes(at: "/d/made")?.kind == .directory)
    #expect(try await cache.list("/d").map(\.name).contains("made"))

    // setModified / setPermissions
    try await warm()
    try await cache.setModified("/d/a.txt", to: Date(timeIntervalSince1970: 1_650_000_000))
    #expect(try await cache.attributes(at: "/d/a.txt")?.modified == Date(timeIntervalSince1970: 1_650_000_000))
    #expect(try await cache.list("/d").first { $0.name == "a.txt" }?.attributes.modified == Date(timeIntervalSince1970: 1_650_000_000))
    try await cache.setPermissions("/d/a.txt", to: 0o400)
    #expect(try await cache.attributes(at: "/d/a.txt")?.permissions == 0o400)
    #expect(try await cache.list("/d").first { $0.name == "a.txt" }?.attributes.permissions == 0o400)

    // move: both folders and the subtree
    try await warm()
    try await cache.move("/d/sub", to: "/d/moved")
    #expect(try await cache.attributes(at: "/d/sub") == nil)
    #expect(try await cache.attributes(at: "/d/sub/inner.txt") == nil)
    #expect(try await cache.attributes(at: "/d/moved/inner.txt")?.size == 5)
    #expect(try await cache.list("/d").map(\.name).contains("moved"))
    #expect(try await cache.list("/d/moved").map(\.name) == ["inner.txt"])

    // remove
    _ = try await cache.list("/d")
    _ = try await cache.list("/d/moved")
    _ = try await cache.attributes(at: "/d/b.txt")
    _ = try await cache.attributes(at: "/d/moved/inner.txt")
    try await cache.remove("/d/b.txt")
    #expect(try await cache.attributes(at: "/d/b.txt") == nil)
    #expect(try await cache.list("/d").map(\.name).contains("b.txt") == false)
    try await cache.remove("/d/moved")
    #expect(try await cache.attributes(at: "/d/moved/inner.txt") == nil)
    #expect(try await cache.list("/d").map(\.name).contains("moved") == false)
}

@Test func aMoveForgetsTheFoldersOfBothEnds() async throws {
    let f = Fixture()
    await f.device.addFile("/one/f", bytes(1))
    await f.device.addDirectory("/two")
    _ = try await f.cache.list("/one")
    _ = try await f.cache.list("/two")
    try await f.cache.move("/one/f", to: "/two/f")
    #expect(try await f.cache.list("/one").isEmpty)
    #expect(try await f.cache.list("/two").map(\.name) == ["f"])
}

@Test func aFailedChangeStillForgetsWhatItMayHaveTouched() async throws {
    let f = Fixture()
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.list("/d")
    await f.device.fail(["remove"])
    await #expect(throws: DeviceFileSystemError.self) { try await f.cache.remove("/d/a") }
    await f.device.fail([])
    await f.device.resetCounts()
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("list") == 1)
}

@Test func aStatThatWasRunningWhenAChangeHappenedIsNotRemembered() async throws {
    let f = Fixture()
    await f.device.addFile("/f", bytes(10))
    await f.device.hold(["attributes"])
    let cache = f.cache
    let early = Task { try await cache.attributes(at: "/f") }
    try await Task.sleep(for: .milliseconds(150))
    try await cache.makeDirectory("/elsewhere")
    await f.device.change("/f", bytes(99), modified: Date(timeIntervalSince1970: 1_700_000_500))
    await f.device.release()
    #expect(try await early.value?.size == 10)         // the caller who asked early gets the answer it waited for
    await f.device.resetCounts()
    #expect(try await cache.attributes(at: "/f")?.size == 99)   // but it was not kept
    #expect(await f.device.count("attributes") == 1)
}

@Test func linksAndVolumeSizesAreRememberedBriefly() async throws {
    let f = Fixture()
    await f.device.addLink("/link", to: "/target")
    #expect(try await f.cache.readLink("/link") == "/target")
    #expect(try await f.cache.readLink("/link") == "/target")
    #expect(await f.device.count("readLink") == 1)
    #expect(try await f.cache.volumeUsage(of: "/").freeBytes == 400)
    _ = try await f.cache.volumeUsage(of: "/")
    #expect(await f.device.count("volumeUsage") == 1)
    f.clock.advance(6)
    _ = try await f.cache.volumeUsage(of: "/")
    #expect(await f.device.count("volumeUsage") == 2)
    try await f.cache.makeDirectory("/new")   // a change can change the free space
    _ = try await f.cache.volumeUsage(of: "/")
    #expect(await f.device.count("volumeUsage") == 3)
}

@Test func invalidateForgetsAFolderAndEverythingBelowIt() async throws {
    let f = Fixture()
    await f.device.addFile("/d/sub/x", bytes(3))
    _ = try await f.cache.list("/d")
    _ = try await f.cache.list("/d/sub")
    await f.cache.invalidate("/d")
    await f.device.resetCounts()
    _ = try await f.cache.list("/d/sub")
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("list") == 2)
    await f.cache.invalidateAll()
    _ = try await f.cache.list("/d")
    #expect(await f.device.count("list") == 3)
}

// MARK: reading

@Test func filesAreReadInAlignedChunksAndEachOnlyOnce() async throws {
    let f = Fixture(chunkSize: 1024)
    let content = bytes(10_000)
    await f.device.addFile("/v.bin", content)
    let window = try await f.cache.read("/v.bin", offset: 1500, length: 2000)
    #expect(window == content.subdata(in: 1500..<3500))
    let reads = await f.device.reads
    #expect(reads.map(\.offset).sorted() == [1024, 2048, 3072])
    #expect(reads.allSatisfy { $0.length == 1024 && $0.offset % 1024 == 0 })
    // a read inside what is held costs nothing
    await f.device.resetCounts()
    #expect(try await f.cache.read("/v.bin", offset: 2000, length: 100) == content.subdata(in: 2000..<2100))
    #expect(try await f.cache.read("/v.bin", offset: 1024, length: 3072) == content.subdata(in: 1024..<4096))
    #expect(await f.device.reads.isEmpty)
    // the last chunk is short, and reading past the end gives what there is
    #expect(try await f.cache.read("/v.bin", offset: 9500, length: 5000) == content.subdata(in: 9500..<10_000))
    #expect((await f.device.reads).last == MemoryDevice.Read(path: "/v.bin", offset: 9216, length: 784))
    #expect(try await f.cache.read("/v.bin", offset: 10_000, length: 10).isEmpty)
    #expect(try await f.cache.read("/v.bin", offset: 50_000, length: 10).isEmpty)
    #expect(try await f.cache.read("/v.bin", offset: 0, length: 0).isEmpty)
}

@Test func readsOfAFolderOrAMissingFileFailWithoutTouchingTheContent() async throws {
    let f = Fixture()
    await f.device.addDirectory("/d")
    await #expect(throws: DeviceFileSystemError.isADirectory("/d")) { try await f.cache.read("/d", offset: 0, length: 10) }
    await #expect(throws: DeviceFileSystemError.notFound("/none")) { try await f.cache.read("/none", offset: 0, length: 10) }
    #expect(await f.device.reads.isEmpty)
}

@Test func theLeastRecentlyUsedChunkGoesFirstWhenTheBudgetIsFull() async throws {
    let f = Fixture(chunkSize: 1000, budget: 4000, readAhead: 0)
    let content = bytes(10_000)
    await f.device.addFile("/v.bin", content)
    for index in 0..<4 { _ = try await f.cache.read("/v.bin", offset: UInt64(index * 1000), length: 1000) }
    #expect(await f.cache.cachedByteCount == 4000)
    _ = try await f.cache.read("/v.bin", offset: 0, length: 1000)      // chunk 0 is used again
    _ = try await f.cache.read("/v.bin", offset: 4000, length: 1000)   // chunk 4 pushes the oldest (chunk 1) out
    #expect(await f.cache.cachedByteCount == 4000)
    #expect(await f.cache.cachedChunkCount == 4)
    await f.device.resetCounts()
    _ = try await f.cache.read("/v.bin", offset: 0, length: 1000)
    _ = try await f.cache.read("/v.bin", offset: 2000, length: 1000)
    _ = try await f.cache.read("/v.bin", offset: 3000, length: 1000)
    _ = try await f.cache.read("/v.bin", offset: 4000, length: 1000)
    #expect(await f.device.reads.isEmpty)
    #expect(try await f.cache.read("/v.bin", offset: 1000, length: 1000) == content.subdata(in: 1000..<2000))
    #expect(await f.device.reads.map(\.offset) == [1000])
}

@Test func theBudgetHoldsWhateverIsRead() async throws {
    let f = Fixture(chunkSize: 512, budget: 5000, readAhead: 2)
    let content = bytes(100_000)
    await f.device.addFile("/v.bin", content)
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<200 {
        let offset = UInt64.random(in: 0..<100_000, using: &generator)
        let length = Int.random(in: 1...3000, using: &generator)
        let window = try await f.cache.read("/v.bin", offset: offset, length: length)
        #expect(window == content.subdata(in: Int(offset)..<min(100_000, Int(offset) + length)))
        #expect(await f.cache.cachedByteCount <= 5000)
    }
    await f.cache.settle()
    #expect(await f.cache.cachedByteCount <= 5000)
}

@Test func aFileThatChangedIsNeverServedFromAnOlderCopy() async throws {
    let f = Fixture(itemTTL: 3)
    await f.device.addFile("/v.bin", bytes(3000, seed: 1))
    #expect(try await f.cache.read("/v.bin", offset: 0, length: 3000) == bytes(3000, seed: 1))
    // new time, same size
    await f.device.change("/v.bin", bytes(3000, seed: 2), modified: Date(timeIntervalSince1970: 1_700_001_000))
    f.clock.advance(3.5)
    #expect(try await f.cache.read("/v.bin", offset: 0, length: 3000) == bytes(3000, seed: 2))
    // new size, same time
    await f.device.change("/v.bin", bytes(2500, seed: 3), modified: Date(timeIntervalSince1970: 1_700_001_000))
    f.clock.advance(3.5)
    #expect(try await f.cache.read("/v.bin", offset: 0, length: 3000) == bytes(2500, seed: 3))
    // a change made through the cache is seen at once
    let source = try tempFile(bytes(1500, seed: 4))
    defer { try? FileManager.default.removeItem(at: source) }
    try await f.cache.upload(from: source, to: "/v.bin", permissions: 0o644, modified: Date(timeIntervalSince1970: 1_700_002_000))
    #expect(try await f.cache.read("/v.bin", offset: 0, length: 3000) == bytes(1500, seed: 4))
    // and chunks of a file that is gone are gone
    try await f.cache.remove("/v.bin")
    #expect(await f.cache.cachedByteCount == 0)
}

@Test func aFileThatShrankUnderTheCacheYieldsWhatIsLeftAndIsLookedAtAgain() async throws {
    let f = Fixture(itemTTL: 100)
    await f.device.addFile("/v.bin", bytes(3000, seed: 1))
    _ = try await f.cache.attributes(at: "/v.bin")
    await f.device.change("/v.bin", bytes(1200, seed: 1), modified: Date(timeIntervalSince1970: 1_700_003_000))
    let window = try await f.cache.read("/v.bin", offset: 0, length: 3000)
    #expect(window == bytes(1200, seed: 1))                     // only what the device has
    await f.device.resetCounts()
    #expect(try await f.cache.attributes(at: "/v.bin")?.size == 1200)   // forgotten: asked again
    #expect(await f.device.count("attributes") == 1)
}

@Test func aSequentialReaderGetsTheNextChunkFetchedAhead() async throws {
    let f = Fixture(chunkSize: 1000, readAhead: 1)
    let content = bytes(6000)
    await f.device.addFile("/v.bin", content)
    _ = try await f.cache.read("/v.bin", offset: 0, length: 100)
    await f.cache.settle()
    #expect(await f.device.reads.map(\.offset) == [0])                 // one read alone is not a pattern
    _ = try await f.cache.read("/v.bin", offset: 100, length: 100)     // the next one starts where it ended
    await f.cache.settle()
    #expect(await f.device.reads.map(\.offset).sorted() == [0, 1000])
    await f.device.resetCounts()
    // moving into the prefetched chunk costs nothing, and starts the fetch of the one after
    #expect(try await f.cache.read("/v.bin", offset: 1000, length: 500) == content.subdata(in: 1000..<1500))
    #expect(try await f.cache.read("/v.bin", offset: 1500, length: 500) == content.subdata(in: 1500..<2000))
    await f.cache.settle()
    #expect(await f.device.reads.map(\.offset) == [2000])
    // the end of the file is not read past
    for offset in stride(from: 2000, to: 6000, by: 500) { _ = try await f.cache.read("/v.bin", offset: UInt64(offset), length: 500) }
    await f.cache.settle()
    #expect(await f.device.reads.map(\.offset).sorted() == [2000, 3000, 4000, 5000])
}

@Test func jumpingAroundDoesNotReadAhead() async throws {
    let f = Fixture(chunkSize: 1000, readAhead: 2)
    await f.device.addFile("/v.bin", bytes(20_000))
    for offset in [0, 9000, 3000, 15_000, 6000] { _ = try await f.cache.read("/v.bin", offset: UInt64(offset), length: 100) }
    await f.cache.settle()
    #expect(await f.device.reads.count == 5)
}

@Test func readAheadCanBeSwitchedOffAndDeeper() async throws {
    let off = Fixture(chunkSize: 1000, readAhead: 0)
    await off.device.addFile("/v.bin", bytes(8000))
    for offset in [0, 100, 200, 300] { _ = try await off.cache.read("/v.bin", offset: UInt64(offset), length: 100) }
    await off.cache.settle()
    #expect(await off.device.reads.count == 1)

    let deep = Fixture(chunkSize: 1000, readAhead: 3)
    await deep.device.addFile("/v.bin", bytes(8000))
    _ = try await deep.cache.read("/v.bin", offset: 0, length: 100)
    _ = try await deep.cache.read("/v.bin", offset: 100, length: 100)
    await deep.cache.settle()
    #expect(await deep.device.reads.map(\.offset).sorted() == [0, 1000, 2000, 3000])
}

@Test func aReadTooBigForTheCacheGoesStraightToTheDevice() async throws {
    let f = Fixture(chunkSize: 1000, budget: 4000)
    let content = bytes(20_000)
    await f.device.addFile("/v.bin", content)
    #expect(try await f.cache.read("/v.bin", offset: 500, length: 10_000) == content.subdata(in: 500..<10_500))
    #expect(await f.device.reads == [MemoryDevice.Read(path: "/v.bin", offset: 500, length: 10_000)])
    #expect(await f.cache.cachedByteCount == 0)
}

@Test func manyConcurrentRandomReadsAllGetTheRightBytes() async throws {
    let f = Fixture(chunkSize: 700, budget: 8000, readAhead: 2)
    let content = bytes(60_000)
    await f.device.addFile("/v.bin", content)
    let cache = f.cache
    let wrong = await withTaskGroup(of: Bool.self) { group in
        for index in 0..<300 {
            group.addTask {
                var generator = SeededGenerator(seed: UInt64(index + 1))
                let offset = Int.random(in: 0..<61_000, using: &generator)
                let length = Int.random(in: 1...5000, using: &generator)
                guard let window = try? await cache.read("/v.bin", offset: UInt64(offset), length: length) else { return false }
                return window != content.subdata(in: min(offset, 60_000)..<min(60_000, offset + length))
            }
        }
        var count = 0
        for await bad in group where bad { count += 1 }
        return count
    }
    #expect(wrong == 0)
    #expect(await f.cache.cachedByteCount <= 8000)
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

@Test func theChunkStoreEvictsFromTheOldEndAndKeepsItsCount() {
    var store = ChunkStore(budget: 30)
    func key(_ index: Int) -> ChunkKey {
        ChunkKey(path: "/f", index: index, attributes: RemoteFileAttributes(kind: .file, size: 100, modified: Date(timeIntervalSince1970: 1), permissions: 0o644))
    }
    for index in 0..<3 { store.insert(key(index), Data(count: 10)) }
    #expect(store.byteCount == 30)
    _ = store.get(key(0))
    store.insert(key(3), Data(count: 10))
    #expect(store.contains(key(0)) && !store.contains(key(1)) && store.contains(key(2)) && store.contains(key(3)))
    store.insert(key(3), Data(count: 15))     // replaced by a bigger one
    #expect(store.byteCount <= 30)
    store.insert(key(9), Data(count: 31))     // bigger than the whole budget: not kept
    #expect(!store.contains(key(9)))
    store.removeAll { $0.index == 0 }
    #expect(!store.contains(key(0)))
    store.removeAll()
    #expect(store.byteCount == 0 && store.count == 0)
}

@Test func aChunkStoreOfManyTinyPiecesIsClearedAndDroppedOnAWorkerThread() async {
    await Task.detached {
        var store = ChunkStore(budget: 1 << 30)
        for index in 0..<300_000 {
            store.insert(ChunkKey(path: "/f", index: index, attributes: RemoteFileAttributes(kind: .file, size: 1, modified: Date(timeIntervalSince1970: 1), permissions: 0o644)), Data(count: 1))
        }
        #expect(store.count == 300_000)
        store.removeAll()
        #expect(store.count == 0)
        for index in 0..<300_000 {
            store.insert(ChunkKey(path: "/g", index: index, attributes: RemoteFileAttributes(kind: .file, size: 1, modified: Date(timeIntervalSince1970: 1), permissions: 0o644)), Data(count: 1))
        }
    }.value
}

@Test func aRefreshDoesNotJoinOrStoreARequestThatStartedBeforeIt() async throws {
    let f = Fixture(directoryMaxAge: 0)
    await f.device.addFile("/d/a", bytes(1))
    _ = try await f.cache.list("/d")
    f.clock.advance(4)
    await f.device.hold(["list"])
    let cache = f.cache
    let early = Task { try await cache.list("/d") }
    try await Task.sleep(for: .milliseconds(150))
    await f.device.addFile("/d/b", bytes(1))
    let refreshed = Task { try await cache.refresh("/d") }
    try await Task.sleep(for: .milliseconds(150))
    await f.device.release()
    #expect(try await early.value.map(\.name) == ["a"])        // it asked before the new file came
    #expect(try await refreshed.value == true)
    #expect(try await cache.list("/d").map(\.name) == ["a", "b"])
    #expect(await f.device.count("list") == 3)
}

@Test func aReaderThatIsCancelledStopsWaitingWhileTheRequestRunsOn() async throws {
    let f = Fixture()
    await f.device.addFile("/f", bytes(3000))
    _ = try await f.cache.attributes(at: "/f")
    await f.device.hold(["read"])
    let cache = f.cache
    let slow = Task { try await cache.read("/f", offset: 0, length: 500) }
    let other = Task { try await cache.read("/f", offset: 100, length: 100) }
    try await Task.sleep(for: .milliseconds(200))
    let start = Date()
    slow.cancel()
    await #expect(throws: CancellationError.self) { try await slow.value }
    #expect(Date().timeIntervalSince(start) < 2)
    await f.device.release()
    #expect(try await other.value == bytes(3000).subdata(in: 100..<200))     // the other reader still got its answer
    await cache.settle()
    #expect(try await cache.read("/f", offset: 0, length: 500) == bytes(3000).subdata(in: 0..<500))
    #expect(await f.device.count("read") == 1)      // the chunk the cancelled reader asked for was kept
}

@Test func listingsAndLinksAreBoundedByTheItemLimit() async throws {
    let device = MemoryDevice()
    let clock = TestClock()
    let cache = CachedDeviceFileSystem(device, configuration: CacheConfiguration(maxItems: 100, clock: { clock.now }))
    for folder in 0..<80 {
        for index in 0..<10 { await device.addFile("/d\(folder)/f\(index)", bytes(1)) }
        _ = try await cache.list("/d\(folder)")
    }
    await device.resetCounts()
    // the newest is still known; the cache did not keep all 800 entries in listings
    _ = try await cache.list("/d79")
    #expect(await device.count("list") == 0)
    _ = try await cache.list("/d0")
    #expect(await device.count("list") == 1)
}


// MARK: names that differ in case

@Test func aNameThatDiffersInCaseFromAListedOneIsAskedOfTheDevice() async throws {
    let f = Fixture()
    await f.device.makeCaseInsensitive()
    await f.device.addFile("/d/img.jpg", bytes(7))
    _ = try await f.cache.list("/d")
    // the listing has `img.jpg`: the device's storage says `IMG.JPG` is that file, so a create of it must see it
    let found = try await f.cache.attributes(at: "/d/IMG.JPG")
    #expect(found?.size == 7)
    #expect(await f.device.count("attributes") == 1)
    // a name that is not there in any case is still missing without asking
    await f.device.resetCounts()
    #expect(try await f.cache.attributes(at: "/d/other.jpg") == nil)
    #expect(await f.device.count("attributes") == 0)
}

@Test func aNameThatDiffersInCaseIsAskedOfTheDeviceWhenTheListingIsDueToo() async throws {
    let f = Fixture(directoryMaxAge: 0, siblingRefreshLimit: 10)
    await f.device.makeCaseInsensitive()
    await f.device.addFile("/d/img.jpg", bytes(7))
    _ = try await f.cache.list("/d")
    f.clock.advance(3.5)
    #expect(try await f.cache.attributes(at: "/d/IMG.jpg")?.size == 7)
}
