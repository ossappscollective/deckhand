import DriveKit
import Foundation
import Testing
@testable import DriveNFS

// What a client that is not the kernel's (any process of this Mac can connect to the port) or a device that lies must not be able to
// do: stop the server, get at the files, lock the client out, make it lose data or delete what is not its own.

// MARK: Extreme numbers

@Test func extremeOffsetsAndCountsAnswerAnErrorAndNeverStopTheServer() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/f.bin", pattern(4096))
        let file = try await h.lookup("f.bin")
        // pending writes: the READ of a file in the staging area is the code that used to add the count to the offset
        #expect(try await h.client.write(file, offset: 0, Data("0123456789".utf8)).status == .ok)
        let offsets: [UInt64] = [.max, .max - 3, .max - 1, 1 << 63, (1 << 62) + 1, 1 << 62, (1 << 62) - 1, 4095, 4096, 4097]
        for offset in offsets {
            let counts: [UInt32] = [0, 1, 100, .max]
            for count in counts {
                let read = try await h.client.read(file, offset: offset, count: count)
                #expect(read.status == .ok, "offset \(offset) count \(count)")
                #expect(read.eof || offset < 4096, "offset \(offset)")
                if offset >= 4096 { #expect(read.data.isEmpty, "offset \(offset)") }
            }
        }
        // the same for a file that has nothing pending, and for a file that lives only in memory
        await h.device.put("/g.bin", pattern(100))
        let plain = try await h.lookup("g.bin")
        let junk = try await h.client.create(h.root, "._g.bin").handle
        #expect(try await h.client.write(junk, offset: 0, Data("x".utf8)).status == .ok)
        for offset in offsets {
            #expect(try await h.client.read(plain, offset: offset, count: .max).status == .ok)
            #expect(try await h.client.read(junk, offset: offset, count: .max).status == .ok)
        }
        // writes, truncations and listings with absurd positions are refused, not trapped on
        let absurd: [UInt64] = [.max, .max - 3, 1 << 63, (1 << 62) + 1]
        for offset in absurd {
            #expect(try await h.client.write(file, offset: offset, Data("tail".utf8)).status == .fbig)
            #expect(try await h.client.write(junk, offset: offset, Data("tail".utf8)).status == .fbig)
        }
        #expect(try await h.client.setattr(file, size: .max).0 == .fbig)
        #expect(try await h.client.setattr(junk, size: .max).0 == .fbig)
        #expect(try await h.client.setattr(file, size: 1 << 63).0 == .fbig)
        let cookies: [UInt64] = [.max, .max - 1, 1 << 63, 1 << 40]
        for cookie in cookies {
            for plus in [false, true] {
                let page = try await h.client.readdir(h.root, plus: plus, cookie: cookie, verifier: .max)
                #expect(page.status != .ok)
            }
        }
        // still there, and what was written is intact
        let after = try await h.client.read(file, offset: 0, count: 20)
        #expect(after.status == .ok)
        #expect(after.data.prefix(10) == Data("0123456789".utf8))
    }
}

@Test func aDeviceThatReportsAnAbsurdSizeDoesNotStopTheServer() async throws {
    let export = NFSExport(fileSystem: AbsurdDevice(), rootPath: "/", options: Harness.defaults)
    let server = NFSServer(export: export)
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    let file = try await client.lookup(root, "huge.bin")
    #expect(file.status == .ok)
    #expect(file.attr?.size == UInt64.max)
    #expect((file.attr?.used ?? 0) >= 4096)
    #expect(try await client.getattr(root).0 == .ok)
    #expect(try await client.readdir(root, plus: true).status == .ok)
    client.close()
    await server.stop()
}

/// A device whose one file says it is as big as a file can get.
private actor AbsurdDevice: DeviceFileSystem {
    func attributes(at path: String) async throws -> RemoteFileAttributes? {
        switch path {
        case "/": RemoteFileAttributes(kind: .directory, size: 4096, modified: Date(), permissions: 0o755)
        case "/huge.bin": RemoteFileAttributes(kind: .file, size: .max, modified: Date(), permissions: 0o644)
        default: nil
        }
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        [RemoteEntry(name: "huge.bin", attributes: RemoteFileAttributes(kind: .file, size: .max, modified: Date(), permissions: 0o644))]
    }

    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data { Data() }
    func readLink(_ path: String) async throws -> String { throw DeviceFileSystemError.notFound(path) }
    func download(_ path: String, to destination: URL) async throws {}
    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {}
    func makeDirectory(_ path: String) async throws {}
    func remove(_ path: String) async throws {}
    func move(_ path: String, to destination: String) async throws {}
    func setModified(_ path: String, to date: Date) async throws {}
    func setPermissions(_ path: String, to permissions: UInt16) async throws {}
    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage { RemoteVolumeUsage(totalBytes: 1 << 30, freeBytes: 1 << 29) }
}

// MARK: The mount path

@Test func theMountPathIsASecretOfTheServerAndMountWithoutItGetsNothing() async throws {
    let device = FakeDevice()
    await device.put("/secret.txt", text: "private")
    let server = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults), displayName: "Pixel 8")
    let port = try await server.start()
    let path = server.mountPath
    #expect(path.count == 33 && path.hasPrefix("/"))
    #expect(server.volumeName == "Pixel 8" && server.volumePath == path + "/Pixel 8")
    #expect(path != NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults)).mountPath)
    // a process that only found the port
    let stranger = try NFSTestClient(port: port)
    for guess in ["/", "//", "/secret", "", "/" + String(repeating: "0", count: 32), path + "x", String(path.dropLast()),
                  "/" + String(repeating: "0", count: 32) + "/Pixel 8", "/Pixel 8", "//Pixel 8", "/Pixel 8/" + path.dropFirst()] {
        #expect(try await stranger.mount(path: guess).status == 2, "\(guess)")
    }
    // it cannot learn the path from the server either
    var export = try await stranger.call(program: 100005, procedure: 5).body
    #expect(try export.bool() == false)
    var dump = try await stranger.call(program: 100005, procedure: 2).body
    #expect(try dump.bool() == false)
    // nor use a handle it made up
    #expect(try await stranger.getattr([UInt8](repeating: 7, count: NFSLimits.handleSize)).0 != .ok)
    stranger.close()
    // the mount: the path in the mount arguments is the one the server answers to, and it ends with the name of the volume
    let arguments = NFSMount.arguments(port: port, mountPoint: "/Volumes/X")
    #expect(arguments[2] == "127.0.0.1:" + path + "/Pixel 8")
    let client = try NFSTestClient(port: port)
    let mounted = try await client.mount(path: path + "/Pixel 8")
    #expect(mounted.status == 0)
    #expect(try await client.lookup(mounted.handle, "secret.txt").status == .ok)
    // the secret alone still mounts, to the same root
    #expect(try await client.mount(path: path).handle == mounted.handle)
    client.close()
    await server.stop()
    // a stopped server has no path to mount
    #expect(NFSMount.arguments(port: port, mountPoint: "/Volumes/X")[2] == "127.0.0.1:/")
}

@Test func onlyTheVolumesOfTheServerAreTakenForDeckhandDrives() {
    let ours = "/" + String(repeating: "a1", count: 16)
    #expect(NFSMountPaths.isOurSource("127.0.0.1:/", host: "127.0.0.1"))
    #expect(NFSMountPaths.isOurSource("127.0.0.1:" + ours, host: "127.0.0.1"))
    // with the name of the volume: whatever it says, as long as it is one path component
    for name in ["Pixel 8", "Pixel port=1", "Pixel, port=1,soft", "it's \"quoted\"", "Pixel 8 \u{1F4F1}", "Café", "e\u{301}", "-o rw", "a:b", "a b\\c", "$(x)", "..", "."] {
        #expect(NFSMountPaths.isOurSource("127.0.0.1:" + ours + "/" + name, host: "127.0.0.1"), "\(name)")
    }
    #expect(NFSMountPaths.isOurSource("127.0.0.1:" + ours + "/", host: "127.0.0.1"))
    // a folder of the user's own that an NFS server on this Mac exports is not ours, whatever its name
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/Users/me/Projects", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/Pixel 8", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/" + String(repeating: "a", count: 31), host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/" + String(repeating: "A", count: 32), host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/" + String(repeating: "a", count: 33), host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/" + String(repeating: "a", count: 31) + "g", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:" + ours + "x", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:" + ours + "x/Pixel", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:" + ours + "/sub/dir", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:" + ours + "/Pixel/", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:/Users" + ours, host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1:" + ours + "/sub/dir", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("10.0.0.2:/", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("10.0.0.2:" + ours + "/Pixel 8", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("localhost:" + ours + "/Pixel 8", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("127.0.0.1" + ours + "/Pixel 8", host: "127.0.0.1"))
    #expect(!NFSMountPaths.isOurSource("", host: "127.0.0.1"))
    let token = NFSMountPaths.makeToken()
    #expect(NFSMountPaths.isOurSource("127.0.0.1:" + token, host: "127.0.0.1"))
    #expect(NFSMountPaths.isOurSource("127.0.0.1:" + token + "/Pixel 8", host: "127.0.0.1"))
    // the public way for the app's side
    #expect(NFSMount.isOurSource("127.0.0.1:" + token + "/Pixel 8"))
    #expect(!NFSMount.isOurSource("127.0.0.1:/Users/me"))
}

@Test func theNameOfAVolumeIsCleanedForAMountPath() {
    let clean = NFSMountPaths.sanitizedName
    #expect(clean("Pixel 8") == "Pixel 8")
    #expect(clean("  Pixel 8\t ") == "Pixel 8")
    #expect(clean("Pixel/8") == "Pixel-8")
    #expect(clean("/") == "-")
    #expect(clean("../../etc") == "..-..-etc")
    #expect(clean("a\u{0}b") == "a b")
    #expect(clean("a\nb\r\nc\u{7f}d\u{85}e\u{2028}f\u{2029}g") == "a b  c d e f g")
    #expect(clean("") == "Android" && clean("   ") == "Android" && clean("\u{0}\n") == "Android")
    #expect(clean(".") == "Android" && clean("..") == "Android" && clean(" .. ") == "Android")
    #expect(clean("...") == "...")
    // what a device may be called stays as it is
    for name in ["it's \"quoted\"", "Pixel port=1", "-o rw", "Café", "e\u{301}", "Pixel 8 \u{1F4F1}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "a:b", "日本語 の 端末", "a\\b", "$(id)", "\u{202E}x"] {
        #expect(clean(name) == name, "\(name)")
    }
    // at most 120 bytes, whole characters
    let long = String(repeating: "a", count: 500)
    #expect(clean(long) == String(repeating: "a", count: 120))
    #expect(clean(String(repeating: "é", count: 100)).utf8.count == 120)
    #expect(clean(String(repeating: "é", count: 100)) == String(repeating: "é", count: 60))
    let emoji = clean(String(repeating: "\u{1F4F1}", count: 50))
    #expect(emoji == String(repeating: "\u{1F4F1}", count: 30))
    // a character is not cut in two: a family is 18 bytes, and the one that does not fit goes whole
    let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
    let families = clean("ab" + String(repeating: family, count: 10))
    #expect(families == "ab" + String(repeating: family, count: 6) && families.utf8.count == 110)
    // an accent stays with its letter
    #expect(clean(String(repeating: "a", count: 119) + "e\u{301}") == String(repeating: "a", count: 119))
    // spaces left at the end of a cut name go
    #expect(clean(String(repeating: "a", count: 119) + " bbb") == String(repeating: "a", count: 119))
    // a letter with endless accents is one character, and does not fit
    #expect(clean("ee" + "e" + String(repeating: "\u{301}", count: 200)) == "ee")
    #expect(clean("e" + String(repeating: "\u{301}", count: 200)) == "Android")
}

@Test func theMountPathTakesTheSecretAloneOrWithExactlyTheNameOfTheVolume() async throws {
    let device = FakeDevice()
    await device.put("/a.txt", text: "a")
    let server = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults), displayName: "Pixel 8")
    let port = try await server.start()
    let token = server.mountPath
    let client = try NFSTestClient(port: port)
    let root = try await client.mount(path: token).handle
    #expect(!root.isEmpty)
    // accepted: the secret, the secret and the name, with the extra slashes of a client
    for path in [token, token + "/", "/" + token, token + "/Pixel 8", token + "/Pixel 8/", "/" + token + "//Pixel 8", token + "//Pixel 8//", server.volumePath] {
        let answer = try await client.mount(path: path)
        #expect(answer.status == 0 && answer.handle == root, "\(path)")
    }
    // refused: another name, another spelling, a name that goes on, a path below, the name without the secret, a wrong secret
    let wrong = String(token.dropLast()) + (token.last == "0" ? "1" : "0")
    for path in [
        token + "/pixel 8", token + "/Pixel  8", token + "/Pixel 8 ", token + "/Pixel 8x", token + "/Pixel", token + "/Pixel 8/x", token + "/Pixel 8/..",
        token + "/..", token + "/.", token + "/Android", token + "/Pixel 8/Pixel 8", token + "/" + token.dropFirst(), "/Pixel 8" + token,
        "/Pixel 8", "Pixel 8", "/Pixel 8/" + token.dropFirst(), wrong + "/Pixel 8", wrong, token + "/\u{0}", token + "/Pixel 8\u{0}",
        "/" + String(repeating: "0", count: 32) + "/Pixel 8", String(token.dropLast()) + "/Pixel 8",
    ] {
        #expect(try await client.mount(path: path).status == 2, "\(path.debugDescription)")
    }
    // a path that is not UTF-8 is not a name
    var raw = XDRWriter()
    raw.opaque(Array((token + "/").utf8) + [0xff, 0xfe])
    let reply = try await client.call(program: 100005, version: 3, procedure: 1, args: raw)
    var body = reply.body
    #expect(try body.uint32() == 2)
    // the server still tells nothing about the path: EXPORT and DUMP are empty, even after a mount
    var export = try await client.call(program: 100005, procedure: 5).body
    #expect(try export.bool() == false)
    var dump = try await client.call(program: 100005, procedure: 2).body
    var listed: [String] = []
    while try dump.bool() {
        _ = try dump.string(maxLength: 255)
        listed.append(try dump.string(maxLength: 255))
    }
    #expect(listed.allSatisfy { $0 == "/" })
    client.close()
    await server.stop()
}

@Test func theNameOfAVolumeMayBeSpelledWithComposedOrDecomposedAccents() async throws {
    let composed = "Caf\u{e9} de Zo\u{eb}", decomposed = "Cafe\u{301} de Zoe\u{308}"
    let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), displayName: composed)
    let port = try await server.start()
    let client = try NFSTestClient(port: port)
    let token = server.mountPath
    #expect(try await client.mount(path: token + "/" + composed).status == 0)
    #expect(try await client.mount(path: token + "/" + decomposed).status == 0)
    #expect(try await client.mount(path: token + "/Cafe de Zoe").status == 2)
    client.close()
    await server.stop()
}

@Test func hostileDeviceNamesMakeAMountPathThatIsOneComponentAndMounts() async throws {
    let names = [
        "Pixel port=1", "Pixel, port=1,soft", "../../etc/passwd", "/", "//", "a/b/c", "it's \"quoted\"", "`id`; rm -rf ~", "-o rw", "--help",
        "nfs://evil/x", "127.0.0.1:/", "x\nport=1\n", "\u{0}", "", " ", ".", "..", "Pixel 8 \u{1F4F1}\u{FE0F}", String(repeating: "x", count: 1000), "\u{202E}gpj.exe",
    ]
    for name in names {
        let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), displayName: name)
        let port = try await server.start()
        let token = server.mountPath
        let volume = try #require(server.volumeName)
        #expect(!volume.isEmpty && !volume.contains("/") && !volume.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f })
        #expect(volume.utf8.count <= 120 && volume != "." && volume != "..")
        let args = NFSMount.arguments(port: port, mountPoint: "/Users/me/Drives/Pixel")
        // one argument per piece: the source is a single one, and it is ours, whatever the name says
        #expect(args.count == 4 && args[0] == "-o" && args[3] == "/Users/me/Drives/Pixel")
        #expect(args[2] == "127.0.0.1:" + token + "/" + volume)
        #expect(NFSMount.isOurSource(args[2]))
        #expect(args[1].contains("port=\(port)"))
        let client = try NFSTestClient(port: port)
        #expect(try await client.mount(path: String(args[2].dropFirst("127.0.0.1:".count))).status == 0, "\(name.debugDescription)")
        #expect(try await client.mount(path: token).status == 0)
        client.close()
        await server.stop()
    }
}

@Test func aServerWithoutANameMountsFromTheSecretAloneAndAnOpenOneFromTheRoot() async throws {
    let plain = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults))
    #expect(plain.volumeName == nil && plain.volumePath == plain.mountPath)
    let port = try await plain.start()
    #expect(NFSMount.arguments(port: port, mountPoint: "/x")[2] == "127.0.0.1:" + plain.mountPath)
    let client = try NFSTestClient(port: port)
    #expect(try await client.mount(path: plain.mountPath + "/Android").status == 2)
    client.close()
    await plain.stop()
    // an open export has no secret to put a name behind
    let open = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), testOnlyBindAddress: "127.0.0.1", displayName: "Pixel 8")
    #expect(open.volumeName == nil && open.volumePath == "/")
    // a harness may choose the secret
    let chosen = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), testOnlyBindAddress: "127.0.0.1",
                           mountPath: "/" + String(repeating: "b", count: 32), displayName: "")
    #expect(chosen.volumeName == "Android" && chosen.volumePath == "/" + String(repeating: "b", count: 32) + "/Android")
}

@Test func theMountTableOfAStoppedServerFindsNoPath() async throws {
    let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), displayName: "Pixel 8")
    let port = try await server.start()
    #expect(NFSMountPaths.path(forPort: port) == server.volumePath)
    await server.stop()
    #expect(NFSMountPaths.path(forPort: port) == nil)
}

// MARK: Connections

@Test func processesThatHoldConnectionsOpenCannotLockTheClientOut() async throws {
    let server = NFSServer(
        export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), maxConnections: 3, unauthenticatedTimeout: .seconds(600))
    let port = try await server.start()
    var silent: [NFSTestClient] = []
    for _ in 0..<3 { silent.append(try NFSTestClient(port: port)) }
    // the server is full of connections that never say anything: the client of the mount still gets in, and the oldest silent one goes
    let real = try NFSTestClient(port: port)
    let mounted = try await real.mount()
    #expect(mounted.status == 0)
    #expect(try await real.getattr(mounted.handle).0 == .ok)
    #expect(try await silent[0].readRecord() == nil)
    // a connection that proved itself is not the one that makes room
    for client in silent.dropFirst() { _ = try? await client.mount(path: "/nope") }
    let second = try NFSTestClient(port: port)
    #expect(try await second.mount().status == 0)
    #expect(try await real.getattr(mounted.handle).0 == .ok)
    for client in silent + [real, second] { client.close() }
    await server.stop()
}

@Test func aConnectionThatNeverNamesTheMountIsClosedAfterAWhile() async throws {
    let server = NFSServer(
        export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), unauthenticatedTimeout: .milliseconds(300))
    let port = try await server.start()
    let silent = try NFSTestClient(port: port)
    let real = try NFSTestClient(port: port)
    let mounted = try await real.mount()
    let closed = Task.detached { try await silent.readRecord() == nil }
    #expect(try await closed.value)
    // the one that mounted is still served, however long it is quiet
    try await Task.sleep(for: .seconds(1))
    #expect(try await real.getattr(mounted.handle).0 == .ok)
    silent.close()
    real.close()
    await server.stop()
}

// MARK: Listing while a client writes

@Test func aListingTakenBeforeAFolderWasMadeDoesNotDropTheFolderAndWhatIsWrittenInIt() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.putDirectory("/old")
        await h.device.setListsBeforeDelay(true)
        await h.device.delay("list", .milliseconds(600))
        let lister = try NFSTestClient(port: h.port)
        let root = try await lister.mount().handle
        let listing = Task.detached { try await lister.readdir(root, plus: true) }
        #expect(await h.eventually { await h.device.count("list") >= 1 })
        // while the device is still answering the listing: a folder, a file in it, and data
        let folder = try await h.client.mkdir(h.root, "newdir")
        #expect(folder.status == .ok)
        let file = try await h.client.create(folder.handle, "f.txt")
        #expect(file.status == .ok)
        #expect(try await h.client.write(file.handle, offset: 0, Data("acknowledged".utf8)).status == .ok)
        #expect(try await listing.value.status == .ok)
        await h.device.delay("list", nil)
        // the data is where the client left it, and it reaches the device
        #expect(try await h.client.getattr(folder.handle).0 == .ok)
        #expect(try await h.client.getattr(file.handle).0 == .ok)
        #expect(try await h.client.read(file.handle, offset: 0, count: 100).data == Data("acknowledged".utf8))
        #expect(try await h.client.commit(file.handle).0 == .ok)
        #expect(await h.device.data("/newdir/f.txt") == Data("acknowledged".utf8))
        // a second listing shows the folder
        #expect(try await h.client.readAll(h.root, plus: false).names.contains("newdir"))
        lister.close()
    }
}

@Test func aFolderThatReallyLeftTheDeviceIsStillForgottenWhenNothingIsPendingBelowIt() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/gone/a.txt", text: "x")
        let folder = try await h.lookup("gone")
        let file = try await h.lookup("gone/a.txt")
        #expect(try await h.client.getattr(file).0 == .ok)
        try await h.device.remove("/gone/a.txt")
        try await h.device.remove("/gone")
        _ = try await h.client.readdir(h.root, plus: false)
        #expect(try await h.client.getattr(folder).0 == .stale)
    }
}

// MARK: Rename

@Test func renameOfABigFileWithPendingDataDoesNotHoldEveryOtherChange() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    options.commitPatience = .milliseconds(200)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/a.bin", text: "old")
        let file = try await h.lookup("a.bin")
        #expect(try await h.client.write(file, offset: 0, Data("new data".utf8)).status == .ok)
        await h.device.delay("upload", .seconds(2))
        // the upload is longer than a client waits: it is told to ask again, and the upload goes on
        let started = ContinuousClock.now
        #expect(try await h.client.rename(h.root, "a.bin", h.root, "b.bin") == .jukebox)
        #expect(ContinuousClock.now - started < .seconds(1))
        // meanwhile the rest of the export is not stuck behind it
        let other = ContinuousClock.now
        #expect(try await h.client.mkdir(h.root, "other").status == .ok)
        #expect(try await h.client.create(h.root, "c.txt").status == .ok)
        #expect(ContinuousClock.now - other < .seconds(1))
        // asked again once the upload is done, the rename happens, with the data
        var status = NFSStat.jukebox
        for _ in 0..<40 where status == .jukebox {
            try await Task.sleep(for: .milliseconds(150))
            status = try await h.client.rename(h.root, "a.bin", h.root, "b.bin")
        }
        #expect(status == .ok)
        #expect(await h.device.data("/b.bin") == Data("new data".utf8))
        #expect(await h.device.exists("/a.bin") == false)
    }
}

// MARK: Idle upload

@Test func aWriteDuringTheIdleUploadIsUploadedToo() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .milliseconds(200)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/log.txt", text: "")
        let file = try await h.lookup("log.txt")
        #expect(try await h.client.write(file, offset: 0, Data("first".utf8)).status == .ok)
        await h.device.delay("upload", .milliseconds(700))
        #expect(await h.eventually { await h.device.count("upload") >= 1 })
        // the upload of "first" is running now: this write arrives while it does
        #expect(try await h.client.write(file, offset: 5, Data("-second".utf8)).status == .ok)
        await h.device.delay("upload", nil)
        // nobody commits: the idle flush alone must bring it
        #expect(await h.eventually(10) { await h.device.data("/log.txt") == Data("first-second".utf8) })
        #expect(await h.eventually { h.server.stats.pendingWrites == 0 })
    }
}

// MARK: Names that look like the client's own

@Test func onlyTheKernelsNameForARemovedOpenFileIsDeletedWhenTheServerStops() async throws {
    #expect(MacJunk.isSillyRename(".nfs.0001.0002"))
    #expect(MacJunk.isSillyRename(".nfs.00000123.00AB"))
    #expect(MacJunk.isSillyRename(".nfs.dead.beef"))
    #expect(!MacJunk.isSillyRename(".nfs.keep.pdf"))
    #expect(!MacJunk.isSillyRename(".nfs.report"))
    #expect(!MacJunk.isSillyRename(".nfs.."))
    #expect(!MacJunk.isSillyRename(".nfs.1.2.3"))
    #expect(!MacJunk.isSillyRename(".nfs.12345678901234567.1"))
    #expect(!MacJunk.isSillyRename(".nfs.0001"))
    #expect(!MacJunk.isSillyRename("nfs.0001.0002"))

    let device = FakeDevice()
    await device.put("/report.pdf", text: "my work")
    await device.putDirectory("/dir")
    await device.put("/other.txt", text: "other")
    let server = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults))
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    // a name the user chose: refused, the file stays what it was
    #expect(try await client.rename(root, "report.pdf", root, ".nfs.keep.pdf") != .ok)
    // the kernel's name, but into another folder: it renames in the folder of the file
    let dir = try await client.lookup(root, "dir").handle
    #expect(try await client.rename(root, "other.txt", dir, ".nfs.0001.0002") != .ok)
    await server.stop()
    #expect(await device.data("/report.pdf") == Data("my work".utf8))
    #expect(await device.data("/other.txt") == Data("other".utf8))
    client.close()
}

// MARK: Memory

@Test func theFilesOfMacOSThatOnlyLiveInMemoryAreBounded() async throws {
    var options = Harness.defaults
    options.maxOverlayNodes = 20
    try await Harness.run(options: options) { (h) async throws in
        var handles: [[UInt8]] = []
        for index in 0..<200 {
            let made = try await h.client.create(h.root, "._file\(index)")
            #expect(made.status == .ok, "\(index)")
            handles.append(made.handle)
        }
        let known = await h.export.inodeCount
        #expect(known <= 30, "\(known) nodes after 200 files of macOS")
        // the newest are there, the oldest were forgotten (their handles are stale), and the rest of the volume is as it was
        #expect(try await h.client.getattr(handles[199]).0 == .ok)
        #expect(try await h.client.getattr(handles[0]).0 == .stale)
        #expect(try await h.client.getattr(h.root).0 == .ok)
        // folders of macOS count too
        for index in 0..<100 { #expect(try await h.client.mkdir(h.root, "._dir\(index)").status == .ok) }
        #expect(await h.export.inodeCount <= 30)
    }
}
