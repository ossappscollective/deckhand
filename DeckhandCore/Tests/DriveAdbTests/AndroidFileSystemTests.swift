import Darwin
import DriveKit
import Foundation
import Testing
@testable import DriveAdb

/// A fake adb server with a device folder, and a file system talking to it. It is torn down (the server stopped, its threads and
/// sockets gone, the device folder removed) when the test lets go of it.
final class Rig: Sendable {
    let server: FakeAdbServer
    let fileSystem: AndroidDeviceFileSystem

    init(features: Set<String>? = nil, readTimeout: TimeInterval = 10, maxConnections: Int = 8, root: String? = nil,
         startServer: (@Sendable () -> Void)? = nil, dribble: Bool = false, maxListingEntries: Int = 1_000_000) throws {
        server = try FakeAdbServer()
        if let features { server.features = features }
        server.dribbles = dribble
        try server.start()
        fileSystem = AndroidDeviceFileSystem(serial: server.serial, root: root,
                                             options: AdbOptions(port: server.port, readTimeout: readTimeout, maxConnections: maxConnections,
                                                                 startServer: startServer, maxListingEntries: maxListingEntries))
    }

    deinit { server.teardown() }

    func path(_ relative: String) -> String { server.path(relative) }

    static let v1Features: Set<String> = ["shell_v2"]
    static let oldestFeatures: Set<String> = []
}

private func scratchFile(_ data: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dh-adb-test-\(UUID().uuidString.prefix(8))")
    try data.write(to: url)
    return url
}

private func pattern(_ count: Int, seed: UInt8 = 1) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8 &+ Int(seed)) })
}

// MARK: attributes and listings

@Test(arguments: [Rig.v1Features, ["stat_v2", "ls_v2", "shell_v2"]])
func attributesAndListingsUseTheSyncVersionTheDeviceAdvertises(features: Set<String>) async throws {
    let rig = try Rig(features: features)
    let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    try rig.server.write("docs/a.txt", Data("hello".utf8), modified: stamp)
    try rig.server.write("docs/sub/b.bin", pattern(5000))
    try FileManager.default.createSymbolicLink(atPath: rig.path("docs/link"), withDestinationPath: "a.txt")

    let file = try #require(try await rig.fileSystem.attributes(at: rig.path("docs/a.txt")))
    #expect(file.kind == .file)
    #expect(file.size == 5)
    #expect(file.modified == stamp)
    #expect(file.permissions == 0o644)
    #expect(try await rig.fileSystem.attributes(at: rig.path("docs"))?.kind == .directory)
    #expect(try await rig.fileSystem.attributes(at: rig.path("docs/link"))?.kind == .symlink)
    #expect(try await rig.fileSystem.attributes(at: rig.path("docs/missing")) == nil)

    let entries = try await rig.fileSystem.list(rig.path("docs"))
    #expect(entries.map(\.name).sorted() == ["a.txt", "link", "sub"])
    #expect(entries.first { $0.name == "a.txt" }?.attributes == file)
    #expect(entries.first { $0.name == "sub" }?.attributes.kind == .directory)
    #expect(entries.first { $0.name == "link" }?.attributes.kind == .symlink)
    #expect(try await rig.fileSystem.readLink(rig.path("docs/link")) == "a.txt")

    let v2 = features.contains("stat_v2")
    #expect(rig.server.syncCount(v2 ? "LST2" : "STAT") == 4)
    #expect(rig.server.syncCount(v2 ? "LIS2" : "LIST") == 1)
    #expect(rig.server.syncCount(v2 ? "STAT" : "LST2") == 0)
}

@Test func sizesAbove4GiBComeFromSyncV2() async throws {
    let rig = try Rig()
    let path = rig.path("sparse.bin")
    let descriptor = open(path, O_WRONLY | O_CREAT, 0o644)
    ftruncate(descriptor, 5 * 1024 * 1024 * 1024 + 7)
    close(descriptor)
    #expect(try await rig.fileSystem.attributes(at: path)?.size == 5 * 1024 * 1024 * 1024 + 7)
    #expect(try await rig.fileSystem.list(rig.path("")).first { $0.name == "sparse.bin" }?.attributes.size == 5 * 1024 * 1024 * 1024 + 7)
}

@Test(arguments: [Rig.v1Features, Rig.oldestFeatures])
func sizesAbove4GiBAreAskedOfTheShellWhereSyncSaysThemModulo2To32(features: Set<String>) async throws {
    let rig = try Rig(features: features)
    let big = UInt64(5) * 1024 * 1024 * 1024 + 7
    let descriptor = open(rig.path("sparse.bin"), O_WRONLY | O_CREAT, 0o644)
    ftruncate(descriptor, off_t(big))
    close(descriptor)
    try rig.server.write("small.txt", Data("hello".utf8))
    #expect(try await rig.fileSystem.attributes(at: rig.path("sparse.bin"))?.size == big)
    #expect(try await rig.fileSystem.attributes(at: rig.path("small.txt"))?.size == 5)
    let entries = try await rig.fileSystem.list(rig.path(""))
    #expect(entries.first { $0.name == "sparse.bin" }?.attributes.size == big)
    #expect(entries.first { $0.name == "small.txt" }?.attributes.size == 5)
}

@Test(arguments: [Rig.v1Features, ["stat_v2", "ls_v2", "shell_v2"]])
func aFolderTheShellCannotOpenIsARefusalNotAnEmptyFolder(features: Set<String>) async throws {
    let rig = try Rig(features: features)
    let locked = rig.path("locked")
    try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
    try rig.server.write("locked/inside.txt", Data("x".utf8))
    chmod(locked, 0)
    defer { chmod(locked, 0o755) }
    // adbd lists a folder it cannot open as an empty one: shown as such, every file in it would look deleted
    await #expect(throws: DeviceFileSystemError.permissionDenied(locked)) { try await rig.fileSystem.list(locked) }
    // and what is in it answers with the device's error number, not a generic failure (the first version of the protocol has none)
    if features.contains("stat_v2") {
        await #expect(throws: DeviceFileSystemError.permissionDenied(locked + "/inside.txt")) {
            try await rig.fileSystem.attributes(at: locked + "/inside.txt")
        }
    }
}

@Test(arguments: [Rig.v1Features, Rig.oldestFeatures])
func aCommandThatPrintsMoreThanItCanIsCutOff(features: Set<String>) async throws {
    let rig = try Rig(features: features)
    let client = AdbClient(serial: rig.server.serial, options: AdbOptions(port: rig.server.port))
    await #expect(throws: AdbError.self) {
        try await client.perform { token in try client.runShell("head -c 3000000 /dev/zero", token: token) }
    }
    await #expect(throws: AdbError.self) {
        try await client.perform { token in try client.streamShell("head -c 5000 /dev/zero", token: token, maxOutput: 1000) { _ in } }
    }
    let within = try await client.perform { token -> Int in
        let collected = ByteTally()
        _ = try client.streamShell("head -c 5000 /dev/zero", token: token, maxOutput: 5000) { collected.add($0.count) }
        return collected.total
    }
    #expect(within == 5000)
}

private final class ByteTally: @unchecked Sendable {
    private(set) var total = 0
    func add(_ count: Int) { total += count }
}

@Test func aListingLongerThanTheLimitIsNotBelieved() async throws {
    let rig = try Rig(maxListingEntries: 10)
    for index in 0..<20 { try rig.server.write("d/file\(index)", Data("x".utf8)) }
    try rig.server.write("e/one", Data("x".utf8))
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.list(rig.path("d")) }
    #expect(try await rig.fileSystem.list(rig.path("e")).map(\.name) == ["one"])
}

@Test func aRenameThatChangesOnlyTheCaseOfAFolderOrAFileWorks() async throws {
    let rig = try Rig()
    try rig.server.write("photos/a.jpg", Data("a".utf8))
    try rig.server.write("notes/file.txt", Data("n".utf8))
    try await rig.fileSystem.move(rig.path("photos"), to: rig.path("Photos"))
    try await rig.fileSystem.move(rig.path("notes/file.txt"), to: rig.path("notes/File.txt"))
    #expect(try await rig.fileSystem.list(rig.path("")).map(\.name).sorted() == ["Photos", "notes"])
    #expect(try await rig.fileSystem.list(rig.path("Photos")).map(\.name) == ["a.jpg"])
    #expect(try await rig.fileSystem.list(rig.path("notes")).map(\.name) == ["File.txt"])
}

@Test func anEmptyFolderAMissingFolderAndAFileAreToldApart() async throws {
    let rig = try Rig()
    try FileManager.default.createDirectory(atPath: rig.path("empty"), withIntermediateDirectories: true)
    try rig.server.write("file.txt", Data("x".utf8))
    #expect(try await rig.fileSystem.list(rig.path("empty")).isEmpty)
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("nope"))) { try await rig.fileSystem.list(rig.path("nope")) }
    await #expect(throws: DeviceFileSystemError.notADirectory(rig.path("file.txt"))) { try await rig.fileSystem.list(rig.path("file.txt")) }
}

@Test func aFolderOfAThousandNamesWithOddCharactersListsWhole() async throws {
    let rig = try Rig(dribble: false)
    var expected: [String] = []
    for index in 0..<1000 {
        let name = "file \(index) ünï 日本 '\"$.txt"
        expected.append(name)
        try rig.server.write("big/\(name)", Data("\(index)".utf8))
    }
    let entries = try await rig.fileSystem.list(rig.path("big"))
    #expect(entries.map(\.name).sorted() == expected.sorted())
}

// MARK: connections

@Test(arguments: [Rig.v1Features, ["stat_v2", "ls_v2", "shell_v2"]])
func manyOperationsShareOneConnectionAndNeverFallOutOfStep(features: Set<String>) async throws {
    // a list frame's trailing padding left unread would shift every answer after it
    let rig = try Rig(features: features)
    try rig.server.write("d/one", Data("1".utf8))
    try rig.server.write("d/two", Data("22".utf8))
    for _ in 0..<25 {
        #expect(try await rig.fileSystem.list(rig.path("d")).count == 2)
        #expect(try await rig.fileSystem.attributes(at: rig.path("d/two"))?.size == 2)
        #expect(try await rig.fileSystem.attributes(at: rig.path("d/none")) == nil)
    }
    #expect(rig.server.peakSyncConnections == 1)
    // one transport for the sync connection, and one for each command (a device of the first sync version is asked the real size
    // of the files that may be too big for it)
    #expect(rig.server.transportRequests == 1 + rig.server.commands.count)
    #expect(rig.fileSystem.idleConnectionCount == 1)
}

@Test func answersThatArriveInTinyPiecesAreAssembled() async throws {
    let rig = try Rig(dribble: true)
    try rig.server.write("d/file.bin", pattern(30_000))
    #expect(try await rig.fileSystem.list(rig.path("d")).map(\.name) == ["file.bin"])
    #expect(try await rig.fileSystem.read(rig.path("d/file.bin"), offset: 100, length: 500) == pattern(30_000).subdata(in: 100..<600))
    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("dh-dribble-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: copy) }
    try await rig.fileSystem.download(rig.path("d/file.bin"), to: copy)
    #expect(try Data(contentsOf: copy) == pattern(30_000))
}

@Test func concurrentOperationsAreBoundedByTheConnectionLimit() async throws {
    let rig = try Rig(maxConnections: 3)
    try rig.server.write("d/f", Data("x".utf8))
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<60 { group.addTask { _ = try? await rig.fileSystem.list(rig.path("d")) } }
    }
    #expect(rig.server.peakSyncConnections <= 3)
    #expect(rig.server.peakSyncConnections >= 2)
    #expect(rig.fileSystem.idleConnectionCount <= 3)
}

@Test func aFailedOperationDoesNotReturnItsConnectionToThePool() async throws {
    let rig = try Rig()
    try rig.server.write("ok.txt", Data("ok".utf8))
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("dh-fail-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: target) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("missing.txt"))) { try await rig.fileSystem.download(rig.path("missing.txt"), to: target) }
    #expect(rig.fileSystem.idleConnectionCount == 0)
    #expect(try await rig.fileSystem.attributes(at: rig.path("ok.txt"))?.size == 2)
    #expect(rig.fileSystem.idleConnectionCount == 1)
}

@Test func anAdbServerThatRestartedIsReconnectedToWithoutTheCallerNoticing() async throws {
    let rig = try Rig()
    try rig.server.write("f.txt", Data("abc".utf8))
    #expect(try await rig.fileSystem.attributes(at: rig.path("f.txt"))?.size == 3)
    #expect(rig.fileSystem.idleConnectionCount == 1)
    let port = rig.server.port
    rig.server.stop()
    try rig.server.start(port: port)
    #expect(try await rig.fileSystem.attributes(at: rig.path("f.txt"))?.size == 3)
    #expect(try await rig.fileSystem.list(rig.path("")).map(\.name) == ["f.txt"])
}

@Test func aStoppedAdbServerIsStartedAgainThroughTheClosure() async throws {
    let calls = Counter()
    let holder = Holder()
    let rig = try Rig(startServer: {
        calls.increment()
        try? holder.server?.start(port: holder.port)
    })
    holder.server = rig.server
    holder.port = rig.server.port
    try rig.server.write("f.txt", Data("abc".utf8))
    rig.server.stop()
    #expect(try await rig.fileSystem.attributes(at: rig.path("f.txt"))?.size == 3)
    #expect(calls.value == 1)
}

@Test func anAdbServerThatCannotBeReachedIsReportedAsThat() async throws {
    let rig = try Rig()
    rig.server.stop()
    do {
        _ = try await rig.fileSystem.attributes(at: rig.path("f.txt"))
        Issue.record("expected a failure")
    } catch let error as DeviceFileSystemError {
        guard case .failed(let message) = error else { Issue.record("wrong error \(error)"); return }
        #expect(message.contains("adb server"))
    }
}

@Test func aDeviceThatIsGoneIsReportedAsGone() async throws {
    let rig = try Rig()
    try rig.server.write("f.txt", Data("abc".utf8))
    #expect(try await rig.fileSystem.attributes(at: rig.path("f.txt")) != nil)
    rig.server.serials = []
    rig.server.dropConnections()
    await #expect(throws: DeviceFileSystemError.deviceGone(rig.server.serial)) { try await rig.fileSystem.attributes(at: rig.path("f.txt")) }
    await #expect(throws: DeviceFileSystemError.deviceGone(rig.server.serial)) { try await rig.fileSystem.makeDirectory(rig.path("x")) }
    // and it works again when the device comes back
    rig.server.serials = [rig.server.serial]
    #expect(try await rig.fileSystem.attributes(at: rig.path("f.txt")) != nil)
}

@Test func aConnectionThatDropsMidAnswerWhileTheDeviceIsGoneIsReportedAsGone() async throws {
    let rig = try Rig()
    try rig.server.write("f.bin", pattern(500_000))
    rig.server.hangUpAfterBytes = 100_000
    rig.server.serials = []   // the cable was pulled: the server hangs up and no longer knows the device
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("dh-gone-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: target) }
    await #expect(throws: DeviceFileSystemError.deviceGone(rig.server.serial)) { try await rig.fileSystem.download(rig.path("f.bin"), to: target) }
}

@Test func aHangUpMidTransferWhileTheDeviceIsStillThereIsAFailure() async throws {
    let rig = try Rig()
    try rig.server.write("f.bin", pattern(500_000))
    rig.server.hangUpAfterBytes = 100_000
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("dh-hangup-\(UUID().uuidString.prefix(6))")
    defer { try? FileManager.default.removeItem(at: target) }
    do {
        try await rig.fileSystem.download(rig.path("f.bin"), to: target)
        Issue.record("expected a failure")
    } catch let error as DeviceFileSystemError {
        guard case .failed = error else { Issue.record("wrong error \(error)"); return }
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    // the next operation gets a good connection
    rig.server.hangUpAfterBytes = nil
    try await rig.fileSystem.download(rig.path("f.bin"), to: target)
    #expect(try Data(contentsOf: target) == pattern(500_000))
}

@Test func anAnswerThatNeverComesTimesOutInsteadOfHanging() async throws {
    let rig = try Rig(readTimeout: 0.4)
    try rig.server.write("d/f", Data("x".utf8))
    rig.server.stalledOps = ["LIS2"]
    let start = Date()
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.list(rig.path("d")) }
    #expect(Date().timeIntervalSince(start) < 5)
    rig.server.stalledOps = []
    #expect(try await rig.fileSystem.list(rig.path("d")).count == 1)
    rig.server.stallsCommands = true
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.makeDirectory(rig.path("new")) }
}

@Test func cancellingATaskClosesItsSocketAtOnce() async throws {
    let rig = try Rig(readTimeout: 30)
    try rig.server.write("d/f", Data("x".utf8))
    rig.server.stalledOps = ["LIS2"]
    let task = Task { try await rig.fileSystem.list(rig.path("d")) }
    try await Task.sleep(for: .milliseconds(300))
    let start = Date()
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(Date().timeIntervalSince(start) < 3)
    #expect(rig.fileSystem.idleConnectionCount == 0)
}

@Test func aTaskCancelledWhileWaitingForAConnectionNeverStarts() async throws {
    let rig = try Rig(readTimeout: 30, maxConnections: 1)
    try rig.server.write("d/f", Data("x".utf8))
    rig.server.stalledOps = ["LIS2"]
    let blocker = Task { try await rig.fileSystem.list(rig.path("d")) }
    try await Task.sleep(for: .milliseconds(200))
    let waiting = Task { try await rig.fileSystem.attributes(at: rig.path("d")) }
    try await Task.sleep(for: .milliseconds(100))
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    blocker.cancel()
    _ = try? await blocker.value
    rig.server.stalledOps = []
    #expect(try await rig.fileSystem.attributes(at: rig.path("d")) != nil)
}

@Test func aCancelThatComesAfterAnOperationLeavesTheSocketInThePoolAlone() async throws {
    let rig = try Rig()
    try rig.server.write("d/f", Data("x".utf8))
    let client = AdbClient(serial: rig.server.serial, options: AdbOptions(port: rig.server.port))
    let path = rig.path("d/f")
    let token = try await client.perform { token in
        _ = try client.runSync(token) { try $0.stat(path) }
        return token
    }
    #expect(client.idleConnectionCount == 1)
    token.cancel()
    let accepted = rig.server.acceptedConnections
    #expect(try await client.withSync { try $0.stat(path)?.size } == 1)
    #expect(rig.server.acceptedConnections == accepted)     // the pooled connection served it: nothing was shut under it
    #expect(client.idleConnectionCount == 1)
}

@Test func anOperationCancelledAtTheEndDoesNotPoolItsSocket() throws {
    let rig = try Rig()
    let socket = try AdbSocket.connect(host: "127.0.0.1", port: rig.server.port, connectTimeout: 2, ioTimeout: 2)
    let token = AdbOperationToken()
    try token.attach(socket)
    token.cancel()
    #expect(token.detach(socket) == false)
    let other = AdbOperationToken()
    try other.attach(socket)
    #expect(other.detach(socket))
    other.cancel()      // nothing is attached any more
    #expect(socket.isOpen)
    socket.close()
}

@Test func aCancelledUploadLeavesNoHalfWrittenFileOnTheDevice() async throws {
    let rig = try Rig(readTimeout: 30)
    try FileManager.default.createDirectory(atPath: rig.path("up"), withIntermediateDirectories: true)
    let source = try scratchFile(pattern(1_000_000))
    defer { try? FileManager.default.removeItem(at: source) }
    rig.server.stallsUploadAfterBytes = 100_000
    let fileSystem = rig.fileSystem
    let target = rig.path("up/big.bin")
    let task = Task { try await fileSystem.upload(from: source, to: target, permissions: 0o644, modified: nil) }
    // the half-written temporary file is there while the upload is stuck
    var started = false
    for _ in 0..<50 where !started {
        try await Task.sleep(for: .milliseconds(100))
        started = try !FileManager.default.contentsOfDirectory(atPath: rig.path("up")).isEmpty
    }
    #expect(started)
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.path("up")).isEmpty)
}

@Test func aReadOfAnyLengthIsAnsweredAndNeverCrashes() async throws {
    let rig = try Rig()
    try rig.server.write("f", pattern(5000))
    #expect(try await rig.fileSystem.read(rig.path("f"), offset: 100, length: Int.max) == pattern(5000).subdata(in: 100..<5000))
    #expect(try await rig.fileSystem.read(rig.path("f"), offset: UInt64.max - 10, length: Int.max).isEmpty)
}

// MARK: ranged reads

@Test(arguments: [["stat_v2", "ls_v2", "shell_v2"], Rig.oldestFeatures])
func rangedReadsEqualTheSameBytesOfTheFile(features: Set<String>) async throws {
    let rig = try Rig(features: features)
    let content = pattern(1_300_000)
    try rig.server.write("v/video.mp4", content)
    let size = content.count
    let windows: [(UInt64, Int)] = [(0, 1), (0, 100), (1, 1), (4095, 2), (4096, 4096), (65_535, 2), (65_536, 65_536), (65_537, 65_535),
                                    (1_048_576, 1_048_576), (1_048_576, 200_000), (999_999, 300_001), (UInt64(size - 10), 100),
                                    (UInt64(size - 1), 1), (UInt64(size), 10), (UInt64(size + 100_000), 10), (123_456, 1_100_000)]
    for (offset, length) in windows {
        let window = try await rig.fileSystem.read(rig.path("v/video.mp4"), offset: offset, length: length)
        let expected = offset >= UInt64(size) ? Data() : content.subdata(in: Int(offset)..<min(size, Int(offset) + length))
        #expect(window == expected, "window at \(offset) of \(length)")
    }
    #expect(try await rig.fileSystem.read(rig.path("v/video.mp4"), offset: 0, length: 0).isEmpty)
}

@Test func aRangedReadOfAMissingFileOrAFolderFailsWithTheDeviceWords() async throws {
    let rig = try Rig()
    try FileManager.default.createDirectory(atPath: rig.path("folder"), withIntermediateDirectories: true)
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("none"))) { try await rig.fileSystem.read(rig.path("none"), offset: 0, length: 10) }
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.read(rig.path("folder"), offset: 0, length: 10) }
}

@Test func theBlockSizeFollowsTheReadSoAlignedMegabytesAreReadWhole() {
    #expect(AndroidDeviceFileSystem.blockSize(offset: 0, length: 1 << 20) == 1 << 20)
    #expect(AndroidDeviceFileSystem.blockSize(offset: 5 << 20, length: 4 << 20) == 1 << 20)
    #expect(AndroidDeviceFileSystem.blockSize(offset: 12345, length: 1 << 20) == 65_536)
    #expect(AndroidDeviceFileSystem.blockSize(offset: 0, length: 4096) == 65_536)
}

// MARK: whole files

@Test func aDownloadIsAtomicAndKeepsTheOldFileWhenItFails() async throws {
    let rig = try Rig()
    let content = pattern(2_000_000, seed: 9)
    try rig.server.write("v/f.bin", content)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dh-dl-\(UUID().uuidString.prefix(6))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appendingPathComponent("copy.bin")
    try Data("old".utf8).write(to: target)

    rig.server.hangUpAfterBytes = 300_000
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.download(rig.path("v/f.bin"), to: target) }
    #expect(try Data(contentsOf: target) == Data("old".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["copy.bin"])

    rig.server.hangUpAfterBytes = nil
    try await rig.fileSystem.download(rig.path("v/f.bin"), to: target)
    #expect(try Data(contentsOf: target) == content)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["copy.bin"])

    // nothing to download from a missing file: the old copy stays
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("v/none"))) { try await rig.fileSystem.download(rig.path("v/none"), to: target) }
    #expect(try Data(contentsOf: target) == content)
}

@Test(arguments: [0, 1, 65_536, 65_537, 262_144, 3_000_000])
func anUploadArrivesWithItsBytesTimeAndPermissionsUnderItsRealNameOnly(size: Int) async throws {
    let rig = try Rig()
    try FileManager.default.createDirectory(atPath: rig.path("up"), withIntermediateDirectories: true)
    let content = pattern(size, seed: 3)
    let source = try scratchFile(content)
    defer { try? FileManager.default.removeItem(at: source) }
    let stamp = Date(timeIntervalSince1970: 1_650_000_000)
    try await rig.fileSystem.upload(from: source, to: rig.path("up/new.bin"), permissions: 0o640, modified: stamp)
    #expect(rig.server.read("up/new.bin") == content)
    let attributes = try #require(try await rig.fileSystem.attributes(at: rig.path("up/new.bin")))
    #expect(attributes.permissions == 0o640)
    #expect(attributes.modified == stamp)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.path("up")) == ["new.bin"])
    #expect(rig.server.commands.contains { $0.hasPrefix("mv -f ") })
    // an existing file is replaced
    try await rig.fileSystem.upload(from: source, to: rig.path("up/new.bin"), permissions: 0o600, modified: nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.path("up")) == ["new.bin"])
    #expect(try await rig.fileSystem.attributes(at: rig.path("up/new.bin"))?.permissions == 0o600)
}

@Test func anUploadThatCannotBeWrittenFailsWithItsReasonAndLeavesNothing() async throws {
    let rig = try Rig()
    try FileManager.default.createDirectory(atPath: rig.path("locked"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: rig.path("dir/inner"), withIntermediateDirectories: true)
    chmod(rig.path("locked"), 0o555)
    defer { chmod(rig.path("locked"), 0o755) }
    let source = try scratchFile(pattern(3_000_000))
    defer { try? FileManager.default.removeItem(at: source) }
    if geteuid() != 0 {
        await #expect(throws: DeviceFileSystemError.permissionDenied(rig.path("locked/f.bin"))) {
            try await rig.fileSystem.upload(from: source, to: rig.path("locked/f.bin"), permissions: 0o644, modified: nil)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.path("locked")).isEmpty)
    }
    await #expect(throws: DeviceFileSystemError.isADirectory(rig.path("dir"))) {
        try await rig.fileSystem.upload(from: source, to: rig.path("dir"), permissions: 0o644, modified: nil)
    }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("nowhere"))) {
        try await rig.fileSystem.upload(from: source, to: rig.path("nowhere/f.bin"), permissions: 0o644, modified: nil)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.path("dir/inner")).isEmpty)
}

// MARK: changes

@Test func changesMapTheDevicesErrorsToDeviceFileSystemErrors() async throws {
    let rig = try Rig()
    try rig.server.write("d/file.txt", Data("x".utf8))
    try rig.server.write("d/full/inner.txt", Data("y".utf8))
    let fs = rig.fileSystem
    try await fs.makeDirectory(rig.path("d/new"))
    #expect(try await fs.attributes(at: rig.path("d/new"))?.kind == .directory)
    await #expect(throws: DeviceFileSystemError.alreadyExists(rig.path("d/new"))) { try await fs.makeDirectory(rig.path("d/new")) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("d/a/b"))) { try await fs.makeDirectory(rig.path("d/a/b")) }
    await #expect(throws: DeviceFileSystemError.notEmpty(rig.path("d/full"))) { try await fs.remove(rig.path("d/full")) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("d/ghost"))) { try await fs.remove(rig.path("d/ghost")) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("d/ghost"))) { try await fs.move(rig.path("d/ghost"), to: rig.path("d/other")) }
    await #expect(throws: DeviceFileSystemError.alreadyExists(rig.path("d/full"))) { try await fs.move(rig.path("d/file.txt"), to: rig.path("d/full")) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("d/ghost"))) { try await fs.setModified(rig.path("d/ghost"), to: Date()) }
    await #expect(throws: DeviceFileSystemError.notFound(rig.path("d/ghost"))) { try await fs.setPermissions(rig.path("d/ghost"), to: 0o600) }

    try await fs.remove(rig.path("d/new"))
    try await fs.remove(rig.path("d/file.txt"))
    #expect(try await fs.list(rig.path("d")).map(\.name) == ["full"])
}

@Test func aMoveReplacesAFileAndRenamesAFolder() async throws {
    let rig = try Rig()
    try rig.server.write("d/a.txt", Data("A".utf8))
    try rig.server.write("d/b.txt", Data("B".utf8))
    try rig.server.write("d/f/x.txt", Data("X".utf8))
    try await rig.fileSystem.move(rig.path("d/a.txt"), to: rig.path("d/b.txt"))
    #expect(rig.server.read("d/b.txt") == Data("A".utf8))
    try await rig.fileSystem.move(rig.path("d/f"), to: rig.path("d/g"))
    #expect(rig.server.read("d/g/x.txt") == Data("X".utf8))
    try await rig.fileSystem.move(rig.path("d/g"), to: rig.path("d/g"))   // nothing to do
    #expect(rig.server.read("d/g/x.txt") == Data("X".utf8))
}

@Test func timesPermissionsAndLinksAreSetAndRead() async throws {
    let rig = try Rig()
    try rig.server.write("d/f.txt", Data("x".utf8))
    let stamp = Date(timeIntervalSince1970: 1_600_000_123)
    try await rig.fileSystem.setModified(rig.path("d/f.txt"), to: stamp)
    try await rig.fileSystem.setPermissions(rig.path("d/f.txt"), to: 0o600)
    let attributes = try #require(try await rig.fileSystem.attributes(at: rig.path("d/f.txt")))
    #expect(attributes.modified == stamp)
    #expect(attributes.permissions == 0o600)
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.readLink(rig.path("d/f.txt")) }
    let usage = try await rig.fileSystem.volumeUsage(of: rig.path("d"))
    #expect(usage.totalBytes > 0 && usage.freeBytes <= usage.totalBytes)
}

@Test func withoutShellV2CommandsStillReportTheirStatusAndErrors() async throws {
    let rig = try Rig(features: ["stat_v2", "ls_v2"])
    try rig.server.write("d/full/x", Data("y".utf8))
    try await rig.fileSystem.makeDirectory(rig.path("d/new"))
    await #expect(throws: DeviceFileSystemError.alreadyExists(rig.path("d/new"))) { try await rig.fileSystem.makeDirectory(rig.path("d/new")) }
    await #expect(throws: DeviceFileSystemError.notEmpty(rig.path("d/full"))) { try await rig.fileSystem.remove(rig.path("d/full")) }
    #expect(try await rig.fileSystem.volumeUsage(of: rig.path("d")).totalBytes > 0)
    #expect(rig.server.commands.allSatisfy { $0.hasPrefix("(") || $0.hasPrefix("dd ") })
}

// MARK: hostile names

private let hostileNames = ["plain", "with space", "it's", "dq\"uote", "$HOME", "$(touch PWNED)", "`touch PWNED`", "a;touch PWNED;b",
                            "a&&touch PWNED", "a||touch PWNED", "new\nline", "tab\there", "ünï 日本 🎉", "*", "?", "-dash", "back\\slash",
                            "a|b", "~", "!bang", "{a,b}", "#hash", "x'y\"z$w", "  spaces  ", "'", "''", "\"", "a>PWNED", "<x", "%s %d", "a,b"]

@Test func everyCommandTakesAnyNameAsOneArgument() async throws {
    let rig = try Rig()
    let base = rig.path("hostile")
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let fs = rig.fileSystem
    let source = try scratchFile(Data("payload".utf8))
    defer { try? FileManager.default.removeItem(at: source) }
    let stamp = Date(timeIntervalSince1970: 1_500_000_000)

    for name in hostileNames {
        let path = base + "/" + name
        let moved = base + "/moved " + name
        try await fs.makeDirectory(path)
        #expect(try await fs.attributes(at: path)?.kind == .directory, "mkdir \(name.debugDescription)")
        try await fs.setPermissions(path, to: 0o700)
        try await fs.setModified(path, to: stamp)
        let attributes = try #require(try await fs.attributes(at: path), "stat \(name.debugDescription)")
        #expect(attributes.permissions == 0o700 && attributes.modified == stamp)
        try await fs.move(path, to: moved)
        #expect(try await fs.attributes(at: path) == nil)
        #expect(try await fs.attributes(at: moved)?.kind == .directory)
        try await fs.remove(moved)
        #expect(try await fs.attributes(at: moved) == nil)

        // files, by the sync protocol and by the temporary name
        try await fs.upload(from: source, to: path, permissions: 0o644, modified: stamp)
        #expect(rig.server.read("hostile/" + name) == Data("payload".utf8), "upload \(name.debugDescription)")
        #expect(try await fs.read(path, offset: 3, length: 3) == Data("loa".utf8))
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("dh-hostile-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: copy) }
        try await fs.download(path, to: copy)
        #expect(try Data(contentsOf: copy) == Data("payload".utf8))
        try await fs.remove(path)

        // a link whose target is the hostile text
        try? FileManager.default.removeItem(atPath: base + "/link")
        try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: name)
        #expect(try await fs.readLink(base + "/link") == name, "readlink \(name.debugDescription)")
        try FileManager.default.removeItem(atPath: base + "/link")
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: base).isEmpty)
    // none of the injected commands ran
    let found = FileManager.default.enumerator(atPath: rig.server.storage.path)?.allObjects.compactMap { $0 as? String }.filter { $0.contains("PWNED") } ?? []
    #expect(found.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: FileManager.default.currentDirectoryPath + "/PWNED"))
    #expect(!FileManager.default.fileExists(atPath: "PWNED"))
}

@Test func quotingWrapsTextInSingleQuotesAndEscapesOnlyThem() {
    #expect(ShellCommands.quote("plain") == "'plain'")
    #expect(ShellCommands.quote("it's") == "'it'\\''s'")
    #expect(ShellCommands.quote("'") == "''\\'''")
    #expect(ShellCommands.quote("$(x) `y` \"z\" \\ \n") == "'$(x) `y` \"z\" \\ \n'")
    #expect(ShellCommands.quote("") == "''")
    #expect(ShellCommands.move("/a b", to: "/c'd") == "mv -f '/a b' '/c'\\''d'")
    #expect(ShellCommands.permissions("/p", 0o4755) == "chmod 4755 '/p'")
    #expect(ShellCommands.permissions("/p", 0o644) == "chmod 644 '/p'")
    #expect(ShellCommands.readBlocks("/f", blockSize: 65_536, skipBlocks: 3, count: 2) == "dd if='/f' bs=65536 skip=3 count=2")
}

@Test func timestampsAreUTCAndTheDevicesZoneDoesNotMatter() {
    #expect(ShellCommands.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
    #expect(ShellCommands.timestamp(Date(timeIntervalSince1970: 1_704_164_645)) == "2024-01-02T03:04:05Z")
    #expect(ShellCommands.timestamp(Date(timeIntervalSince1970: 1_704_164_645.9)) == "2024-01-02T03:04:05Z")
}

@Test func storageUsageIsReadFromTheLastLineOfDf() {
    let toybox = "Filesystem     1K-blocks    Used Available Use% Mounted on\n/dev/fuse       10167132 4549524   5470152  46% /storage/emulated\n"
    #expect(ShellCommands.parseUsage(toybox) == RemoteVolumeUsage(totalBytes: 10_167_132 * 1024, freeBytes: 5_470_152 * 1024))
    #expect(ShellCommands.parseUsage("nothing useful") == nil)
    #expect(ShellCommands.parseUsage("") == nil)
}

@Test func devicePathsAreNormalisedAndConfinedToTheRoot() {
    #expect(DevicePath.normalize("/a//b/./c/../d/") == "/a/b/d")
    #expect(DevicePath.normalize("/../..") == "/")
    #expect(DevicePath.normalize("relative") == nil)
    #expect(DevicePath.normalize("/a\u{0}b") == nil)
    #expect(DevicePath.isInside("/sdcard/a", root: "/sdcard"))
    #expect(DevicePath.isInside("/sdcard", root: "/sdcard"))
    #expect(!DevicePath.isInside("/sdcard2", root: "/sdcard"))
    #expect(DevicePath.isInside("/anything", root: "/"))
    #expect(DevicePath.parent(of: "/a/b") == "/a")
    #expect(DevicePath.parent(of: "/a") == "/")
    #expect(DevicePath.join("/", "x") == "/x")
    #expect(DevicePath.join("/a", "x") == "/a/x")
}

@Test func aRootKeepsEveryOperationInsideIt() async throws {
    let rig = try Rig()
    try rig.server.write("inside/f.txt", Data("x".utf8))
    try rig.server.write("outside/secret.txt", Data("s".utf8))
    let confined = AndroidDeviceFileSystem(serial: rig.server.serial, root: rig.path("inside"),
                                           options: AdbOptions(port: rig.server.port))
    #expect(try await confined.list(rig.path("inside")).map(\.name) == ["f.txt"])
    let secret = rig.path("outside/secret.txt")
    await #expect(throws: DeviceFileSystemError.permissionDenied(secret)) { try await confined.read(secret, offset: 0, length: 1) }
    await #expect(throws: DeviceFileSystemError.self) { try await confined.attributes(at: rig.path("inside/../outside/secret.txt")) }
    await #expect(throws: DeviceFileSystemError.self) { try await confined.remove(secret) }
    await #expect(throws: DeviceFileSystemError.self) { try await confined.move(rig.path("inside/f.txt"), to: rig.path("outside/f.txt")) }
    await #expect(throws: DeviceFileSystemError.self) { try await confined.attributes(at: "relative/path") }
    #expect(rig.server.read("outside/secret.txt") == Data("s".utf8))
}

@Test func aPathLongerThanAdbTakesIsAFailureNotAHang() async throws {
    let rig = try Rig()
    let long = rig.path(String(repeating: "x", count: 1100))
    await #expect(throws: DeviceFileSystemError.self) { try await rig.fileSystem.attributes(at: long) }
    #expect(try await rig.fileSystem.attributes(at: rig.path("")) != nil)
}

@Test func theLimiterGrantsSlotsInOrderAndDropsCancelledWaiters() async throws {
    let limiter = AsyncLimiter(limit: 1)
    try await limiter.acquire()
    let order = OrderRecorder()
    let first = Task { try await limiter.acquire(); await order.add(1) }
    try await Task.sleep(for: .milliseconds(50))
    let second = Task { try await limiter.acquire(); await order.add(2) }
    try await Task.sleep(for: .milliseconds(50))
    let cancelled = Task { try await limiter.acquire(); await order.add(3) }
    try await Task.sleep(for: .milliseconds(50))
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    limiter.release()
    try await first.value
    limiter.release()
    try await second.value
    #expect(await order.values == [1, 2])
    limiter.release()
    try await limiter.acquire()   // everything was handed back
}

private actor OrderRecorder {
    var values: [Int] = []
    func add(_ value: Int) { values.append(value) }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

final class Holder: @unchecked Sendable {
    var server: FakeAdbServer?
    var port: UInt16 = 0
}
