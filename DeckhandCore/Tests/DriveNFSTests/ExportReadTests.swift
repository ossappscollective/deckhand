import DriveKit
import Foundation
import Testing
@testable import DriveNFS

func pattern(_ count: Int, seed: UInt8 = 1) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed) &+ ($0 >> 8)) })
}

// MARK: Attributes

@Test func itemsBelongToTheMacUserWithOwnerAccessForced() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/ro.txt", text: "abc", permissions: 0o444)
        await h.device.putDirectory("/locked")
        let me = geteuid()
        let file = try await h.client.getattr(try await h.lookup("ro.txt"))
        #expect(file.0 == .ok)
        #expect(file.1?.uid == me)
        #expect(file.1?.gid == getegid())
        #expect(file.1?.mode == 0o644)  // owner read and write forced, the rest as the device says
        #expect(file.1?.size == 3)
        #expect(file.1?.nlink == 1)
        #expect(file.1?.used == 4096)
        #expect(file.1?.type == 1)
        let root = try await h.client.getattr(h.root)
        #expect(root.1?.type == 2)
        #expect(((root.1?.mode ?? 0) & 0o700) == 0o700)
        #expect(root.1?.nlink == 2)
        #expect(root.1?.uid == me)
        // every item shares the volume id, and ids differ
        let other = try await h.client.getattr(try await h.lookup("locked"))
        #expect(other.1?.fsid == file.1?.fsid)
        #expect(other.1?.fileid != file.1?.fileid)
    }
}

@Test func theAttributesOfALookedUpFileAreCachedForTheConfiguredTime() async throws {
    try await Harness.run(options: Harness.tuned { $0.attributeCacheTime = .milliseconds(150) }) { (h) async throws in
        await h.device.put("/a.txt", text: "one")
        let handle = try await h.lookup("a.txt")
        await h.device.resetCounters()
        for _ in 0..<20 { #expect(try await h.client.getattr(handle).1?.size == 3) }
        #expect(await h.device.count("attributes") == 0)
        await h.device.put("/a.txt", text: "three!")
        try await Task.sleep(for: .milliseconds(250))
        #expect(try await h.client.getattr(handle).1?.size == 6)
        #expect(await h.device.count("attributes") == 1)
    }
}

// MARK: Names and handles

@Test func lookupFindsDotDotDotAndMissingNames() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/dir/file.txt", text: "x")
        let dir = try await h.lookup("dir")
        #expect(try await h.client.lookup(h.root, ".").handle == h.root)
        // nothing is above the root
        #expect(try await h.client.lookup(h.root, "..").handle == h.root)
        #expect(try await h.client.lookup(dir, "..").handle == h.root)
        #expect(try await h.client.lookup(dir, ".").handle == dir)
        #expect(try await h.client.lookup(dir, "nothing").status == .noent)
        let file = try await h.client.lookup(dir, "file.txt")
        #expect(file.status == .ok)
        #expect(file.dirAttr?.type == 2)
        #expect(try await h.client.lookup(file.handle, "x").status == .notdir)
    }
}

@Test func hostileNamesAreRejectedBeforeTheyReachTheDevice() async throws {
    try await Harness.run(rootPath: "/storage/emulated/0", directories: ["/storage/emulated/0"]) { (h) async throws in
        await h.device.put("/secret.txt", text: "outside the export")
        await h.device.resetCounters()
        let names: [(String, NFSStat)] = [
            ("a/b", .inval), ("../secret.txt", .inval), ("..//", .inval), ("a\u{0}b", .inval), ("", .inval),
            (String(repeating: "x", count: 256), .nameTooLong),
        ]
        for (name, expected) in names {
            #expect(try await h.client.lookup(h.root, name).status == expected, "lookup \(name.debugDescription)")
            #expect(try await h.client.create(h.root, name).status == expected, "create \(name.debugDescription)")
            #expect(try await h.client.mkdir(h.root, name).status == expected, "mkdir \(name.debugDescription)")
            #expect(try await h.client.remove(h.root, name).0 == expected, "remove \(name.debugDescription)")
            #expect(try await h.client.rename(h.root, name, h.root, "ok") == expected, "rename \(name.debugDescription)")
            #expect(try await h.client.rename(h.root, "ok", h.root, name) == expected, "rename to \(name.debugDescription)")
        }
        // "." and ".." cannot be made, moved to or removed
        for name in [".", ".."] {
            #expect(try await h.client.create(h.root, name).status == .exist)
            #expect(try await h.client.mkdir(h.root, name).status == .exist)
            #expect(try await h.client.remove(h.root, name).0 == .inval)
            #expect(try await h.client.remove(h.root, name, directory: true).0 == .inval)
            #expect(try await h.client.rename(h.root, name, h.root, "z") == .inval)
            #expect(try await h.client.rename(h.root, "z", h.root, name) == .exist)
        }
        #expect(try await h.client.lookup(h.root, "secret.txt").status == .noent)
        let touched = await h.device.touched
        #expect(touched.allSatisfy { $0.hasPrefix("/storage/emulated/0") && !$0.contains("..") && !$0.contains("//") }, "\(touched)")
        #expect(await h.device.count("upload") == 0)
        #expect(await h.device.count("makeDirectory") == 0)
    }
}

@Test func malformedAndForeignHandlesAreNotFollowed() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/a.txt", text: "x")
        let good = try await h.lookup("a.txt")
        #expect(try await h.client.getattr([1, 2, 3]).0 == .badHandle)
        #expect(try await h.client.getattr([]).0 == .badHandle)
        #expect(try await h.client.getattr([UInt8](repeating: 7, count: 24)).0 == .badHandle)
        #expect(try await h.client.getattr([UInt8](repeating: 0, count: 64)).0 == .badHandle)
        var tampered = good
        tampered[23] ^= 1  // another file id, same check
        #expect(try await h.client.getattr(tampered).0 == .badHandle)
        // a handle of another export instance is stale, not malformed
        let foreign = NFSExport(fileSystem: h.device, rootPath: "/")
        let foreignRoot = try await foreign.rootHandle()
        #expect(try await h.client.getattr(foreignRoot).0 == .stale)
        // an id this export never made
        var unknown = good
        let fake = UInt64(999_999)
        for index in 0..<8 { unknown[16 + index] = UInt8(truncatingIfNeeded: fake >> UInt64(56 - 8 * index)) }
        #expect(try await h.client.getattr(unknown).0 == .badHandle)  // wrong check for that id
        // handles over 64 bytes do not even decode
        var big = XDRWriter()
        big.opaque([UInt8](repeating: 1, count: 65))
        #expect(try await h.client.call(procedure: 1, args: big).kind == .garbageArgs)
    }
}

@Test func aHandleGoesStaleWhenItsFileIsGone() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/gone.txt", text: "x")
        await h.device.put("/stays.txt", text: "y")
        let gone = try await h.lookup("gone.txt")
        let stays = try await h.lookup("stays.txt")
        // removed through the server
        #expect(try await h.client.remove(h.root, "gone.txt").0 == .ok)
        #expect(try await h.client.getattr(gone).0 == .stale)
        #expect(try await h.client.read(gone, offset: 0, count: 10).status == .stale)
        #expect(try await h.client.getattr(stays).0 == .ok)
        // removed behind the server's back: noticed when the cache expires and the device is asked again
        let other = try await h.lookup("stays.txt")
        #expect(other == stays)
    }
}

@Test func aFileRemovedOnTheDeviceIsNoticedAfterTheCacheTime() async throws {
    try await Harness.run(options: Harness.tuned { $0.attributeCacheTime = .milliseconds(100) }) { (h) async throws in
        await h.device.put("/a.txt", text: "x")
        let handle = try await h.lookup("a.txt")
        try await h.device.remove("/a.txt")
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await h.client.getattr(handle).0 == .stale)
        #expect(try await h.client.lookup(h.root, "a.txt").status == .noent)
    }
}

@Test func theInodeTableIsBoundedAndForgetsTheOldestFirst() async throws {
    try await Harness.run(options: Harness.tuned { $0.maxInodes = 64 }) { (h) async throws in
        for index in 0..<300 { await h.device.put("/f\(index).txt", text: "x") }
        var handles: [[UInt8]] = []
        for index in 0..<300 { handles.append(try await h.lookup("f\(index).txt")) }
        #expect(await h.export.inodeCount <= 70)
        #expect(try await h.client.getattr(handles[0]).0 == .stale)
        #expect(try await h.client.getattr(handles[299]).0 == .ok)
        // a forgotten file is found again under a new id
        let again = try await h.lookup("f0.txt")
        #expect(again != handles[0])
        #expect(try await h.client.getattr(again).0 == .ok)
    }
}

// MARK: Directories

@Test func readdirListsDotsAndEntriesAndHidesTheJunkOfTheMac() async throws {
    try await Harness.run { (h) async throws in
        for name in ["b.txt", "a.txt", "c.txt", ".DS_Store", "._a.txt", ".Spotlight-V100", ".Trashes", ".nfs.0001"] { await h.device.put("/\(name)", text: "x") }
        await h.device.putDirectory("/sub")
        for plus in [false, true] {
            let page = try await h.client.readdir(h.root, plus: plus)
            #expect(page.status == .ok)
            #expect(page.eof)
            #expect(page.entries.map(\.name) == [".", "..", ".metadata_never_index", "a.txt", "b.txt", "c.txt", "sub"])
            #expect(page.entries.map(\.cookie) == [1, 2, 3, 4, 5, 6, 7])
            #expect(page.entries[0].fileid == UInt64(bitPattern: Int64(try await h.client.getattr(h.root).1!.fileid)))
        }
        for hidden in [".DS_Store", "._a.txt", ".Spotlight-V100", ".nfs.0001"] {
            #expect(try await h.client.lookup(h.root, hidden).status == .noent, "\(hidden)")
        }
    }
}

@Test func readdirplusGivesAttributesAndHandlesThatWork() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/a.txt", pattern(1234))
        await h.device.putDirectory("/d")
        let page = try await h.client.readdir(h.root, plus: true)
        let a = try #require(page.entries.first { $0.name == "a.txt" })
        #expect(a.attr?.size == 1234)
        #expect(a.attr?.fileid == a.fileid)
        let handle = try #require(a.handle)
        #expect(try await h.client.getattr(handle).1?.size == 1234)
        #expect(try await h.client.read(handle, offset: 0, count: 10).data == pattern(1234).prefix(10))
        let d = try #require(page.entries.first { $0.name == "d" })
        #expect(d.attr?.type == 2)
        // ".." has no handle, "." has one
        #expect(page.entries[0].handle == h.root)
        #expect(page.entries[1].handle == nil)
    }
}

@Test(arguments: [false, true])
func bigDirectoriesArePagedFromOneDeviceScan(plus: Bool) async throws {
    try await Harness.run { (h) async throws in
        let count = 10_500
        for index in 0..<count { await h.device.put("/many/file-\(String(format: "%05d", index)).bin", Data()) }
        let dir = try await h.lookup("many")
        await h.device.resetCounters()
        let scan = try await h.client.readAll(dir, plus: plus, dirCount: 4096, maxCount: 8192)
        #expect(scan.names.count == count)
        #expect(Set(scan.names).count == count)
        #expect(scan.names == scan.names.sorted())
        #expect(scan.pages > 20)
        #expect(await h.device.count("list") == 1)
        // pages never exceed what the client asked for
        let page = try await h.client.readdir(dir, plus: plus, dirCount: 4096, maxCount: 8192)
        #expect(page.bytes <= 8192 + 28)
        // every new scan asks the device again
        let scans = await h.device.count("list")
        _ = try await h.client.readAll(dir, plus: plus)
        #expect(await h.device.count("list") == scans + 1)
    }
}

/// Found with a Linux client: it caches the pages of a big folder together with the verifier of the scan they came from, and asks
/// for the next page of that scan later. The oldest scan used to go when others started, whatever was paging through it.
@Test func aScanBeingPagedOutlivesNewerIdleOnes() async throws {
    try await Harness.run(options: Harness.tuned { $0.maxSnapshots = 2 }) { (h) async throws in
        for name in ["a", "b", "c"] {
            for index in 0..<50 { await h.device.put("/\(name)/f\(index)", Data()) }
        }
        let a = try await h.lookup("a")
        let b = try await h.lookup("b")
        let c = try await h.lookup("c")
        let firstA = try await h.client.readdir(a, plus: false, maxCount: 600)
        let firstB = try await h.client.readdir(b, plus: false, maxCount: 600)
        let lastA = try #require(firstA.entries.last)
        let lastB = try #require(firstB.entries.last)
        // a is paged again, so b is the scan nobody uses when c starts one
        #expect(try await h.client.readdir(a, plus: false, cookie: lastA.cookie, verifier: firstA.verifier, maxCount: 600).status == .ok)
        #expect(try await h.client.readdir(c, plus: false, maxCount: 600).status == .ok)
        #expect(try await h.client.readdir(a, plus: false, cookie: lastA.cookie, verifier: firstA.verifier, maxCount: 600).status == .ok)
        #expect(try await h.client.readdir(b, plus: false, cookie: lastB.cookie, verifier: firstB.verifier, maxCount: 600).status == .badCookie)
    }
}

@Test func readdirCookiesAndVerifiersAreChecked() async throws {
    try await Harness.run { (h) async throws in
        for index in 0..<50 { await h.device.put("/d/f\(index)", Data()) }
        let dir = try await h.lookup("d")
        let first = try await h.client.readdir(dir, plus: false, maxCount: 600)
        #expect(first.status == .ok)
        #expect(!first.eof)
        let last = try #require(first.entries.last)
        // right verifier: continues exactly after the cookie
        let next = try await h.client.readdir(dir, plus: false, cookie: last.cookie, verifier: first.verifier, maxCount: 600)
        #expect(next.status == .ok)
        #expect(next.entries.first?.cookie == last.cookie + 1)
        // a verifier that no scan has, a cookie past the end, a verifier of another directory
        #expect(try await h.client.readdir(dir, plus: false, cookie: last.cookie, verifier: first.verifier &+ 12345).status == .badCookie)
        #expect(try await h.client.readdir(dir, plus: false, cookie: 99_999, verifier: first.verifier).status == .badCookie)
        #expect(try await h.client.readdir(h.root, plus: false, cookie: last.cookie, verifier: first.verifier).status == .badCookie)
        // a page too small for one entry
        #expect(try await h.client.readdir(dir, plus: false, maxCount: 40).status == .tooSmall)
        #expect(try await h.client.readdir(dir, plus: true, dirCount: 10, maxCount: 4096).status == .tooSmall)
        // a file is not a directory
        await h.device.put("/file", text: "x")
        #expect(try await h.client.readdir(try await h.lookup("file"), plus: false).status == .notdir)
    }
}

@Test func theStatStormAfterAListingNeverReachesTheDevice() async throws {
    try await Harness.run { (h) async throws in
        for index in 0..<300 { await h.device.put("/photos/img-\(index).jpg", pattern(10, seed: UInt8(index % 200))) }
        let dir = try await h.lookup("photos")
        let scan = try await h.client.readAll(dir, plus: true, dirCount: 16384, maxCount: 65536)
        await h.device.resetCounters()
        for name in scan.names {
            let found = try await h.client.lookup(dir, name)
            #expect(found.status == .ok)
            #expect(try await h.client.getattr(found.handle).1?.size == 10)
            #expect(try await h.client.access(found.handle, 0x3f).0 == .ok)
        }
        #expect(await h.device.count("attributes") == 0)
        #expect(await h.device.count("list") == 0)
    }
}

@Test func readdirFailuresMapToNFSErrors() async throws {
    try await Harness.run { (h) async throws in
        await h.device.putDirectory("/d")
        let dir = try await h.lookup("d")
        await h.device.fail("list", with: .deviceGone("emulator-5554"))
        #expect(try await h.client.readdir(dir, plus: false).status == .io)
        await h.device.fail("list", with: .permissionDenied("/d"))
        #expect(try await h.client.readdir(dir, plus: false).status == .acces)
        await h.device.fail("list", with: .notFound("/d"))
        #expect(try await h.client.readdir(dir, plus: false).status == .stale)
        #expect(try await h.client.getattr(dir).0 == .stale)
    }
}

// MARK: Reading

@Test func readReturnsRangesAndEof() async throws {
    try await Harness.run { (h) async throws in
        let data = pattern(100_000)
        await h.device.put("/big.bin", data)
        let file = try await h.lookup("big.bin")
        let head = try await h.client.read(file, offset: 0, count: 4096)
        #expect(head.data == data.prefix(4096))
        #expect(!head.eof)
        #expect(head.attr?.size == 100_000)
        let middle = try await h.client.read(file, offset: 33_333, count: 10_000)
        #expect(middle.data == data.subdata(in: 33_333..<43_333))
        let tail = try await h.client.read(file, offset: 99_000, count: 5000)
        #expect(tail.data == data.suffix(1000))
        #expect(tail.eof)
        let exact = try await h.client.read(file, offset: 90_000, count: 10_000)
        #expect(exact.data.count == 10_000)
        #expect(exact.eof)
        let past = try await h.client.read(file, offset: 200_000, count: 100)
        #expect(past.status == .ok)
        #expect(past.data.isEmpty)
        #expect(past.eof)
        let whole = try await h.client.read(file, offset: 0, count: 1 << 20)
        #expect(whole.data == data)
        #expect(whole.eof)
        #expect(try await h.client.read(h.root, offset: 0, count: 10).status == .isdir)
        // 0 bytes
        #expect(try await h.client.read(file, offset: 5, count: 0).data.isEmpty)
    }
}

@Test func smallSequentialReadsShareDeviceReads() async throws {
    try await Harness.run { (h) async throws in
        let data = pattern(1 << 20)
        await h.device.put("/video.mp4", data)
        let file = try await h.lookup("video.mp4")
        await h.device.resetCounters()
        var received = Data()
        var offset: UInt64 = 0
        while offset < UInt64(data.count) {
            let chunk = try await h.client.read(file, offset: offset, count: 4096)
            received.append(chunk.data)
            offset += UInt64(chunk.data.count)
            if chunk.eof { break }
        }
        #expect(received == data)
        // 256 reads of 4 KiB came from 4 blocks of 256 KiB
        #expect(await h.device.count("read") <= 5)
    }
}

@Test func aChangedFileIsNotServedFromTheCache() async throws {
    try await Harness.run(options: Harness.tuned { $0.attributeCacheTime = .milliseconds(50) }) { (h) async throws in
        await h.device.put("/f.txt", text: "first version", modified: Date(timeIntervalSince1970: 1_700_000_000))
        let file = try await h.lookup("f.txt")
        #expect(try await h.client.read(file, offset: 0, count: 100).data == Data("first version".utf8))
        await h.device.put("/f.txt", text: "second one", modified: Date(timeIntervalSince1970: 1_700_000_100))
        try await Task.sleep(for: .milliseconds(120))
        #expect(try await h.client.read(file, offset: 0, count: 100).data == Data("second one".utf8))
    }
}

@Test func readFailuresMapToNFSErrors() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/f.txt", text: "x")
        let file = try await h.lookup("f.txt")
        await h.device.fail("read", with: .permissionDenied("/f.txt"))
        #expect(try await h.client.read(file, offset: 0, count: 10).status == .acces)
        await h.device.fail("read", with: .deviceGone("serial"))
        #expect(try await h.client.read(file, offset: 0, count: 10).status == .io)
        #expect(try await h.client.read(file, offset: 0, count: 10).status == .ok)
    }
}

@Test func symbolicLinksCanBeReadButNotMade() async throws {
    try await Harness.run { (h) async throws in
        await h.device.putLink("/sdcard", to: "/storage/emulated/0")
        await h.device.put("/f", text: "x")
        let link = try await h.lookup("sdcard")
        #expect(try await h.client.getattr(link).1?.type == 5)
        let target = try await h.client.readlink(link)
        #expect(target.0 == .ok)
        #expect(target.1 == "/storage/emulated/0")
        #expect(try await h.client.readlink(try await h.lookup("f")).0 == .inval)
        // making a link, a hard link or a node is not supported on Android storage
        var symlink = XDRWriter()
        symlink.fileHandle(h.root)
        symlink.string("l")
        symlink.append(NFSTestClient.sattr())
        symlink.string("/x")
        var r = try await h.client.run(.symlink, symlink)
        #expect(try NFSTestClient.status(&r) == .notSupp)
        var link2 = XDRWriter()
        link2.fileHandle(try await h.lookup("f"))
        link2.fileHandle(h.root)
        link2.string("hard")
        var r2 = try await h.client.run(.link, link2)
        #expect(try NFSTestClient.status(&r2) == .notSupp)
        var node = XDRWriter()
        node.fileHandle(h.root)
        node.string("fifo")
        node.uint32(7)
        node.append(NFSTestClient.sattr())
        var r3 = try await h.client.run(.mknod, node)
        #expect(try NFSTestClient.status(&r3) == .notSupp)
        #expect(await h.device.count("makeDirectory") == 0)
        #expect(try await h.client.lookup(h.root, "l").status == .noent)
    }
}

// MARK: File system information

@Test func fsinfoFsstatPathconfAndAccess() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/f.txt", text: "x", permissions: 0o755)
        await h.device.setUsage(RemoteVolumeUsage(totalBytes: 1000, freeBytes: 400))
        let stat = try #require(try await h.client.fsstat(h.root))
        #expect(stat.total == 1000)
        #expect(stat.free == 400)
        var info = XDRWriter()
        info.fileHandle(h.root)
        var r = try await h.client.run(.fsinfo, info)
        #expect(try NFSTestClient.status(&r) == .ok)
        _ = try NFSTestClient.postOp(&r)
        let rtmax = try r.uint32()
        let rtpref = try r.uint32()
        _ = try r.uint32()
        let wtmax = try r.uint32()
        let wtpref = try r.uint32()
        _ = try r.uint32()
        let dtpref = try r.uint32()
        #expect(rtmax == 1 << 20 && rtpref == 1 << 20 && wtmax == 1 << 20 && wtpref == 1 << 20)
        #expect(dtpref >= 4096)
        var pc = XDRWriter()
        pc.fileHandle(h.root)
        var r2 = try await h.client.run(.pathconf, pc)
        #expect(try NFSTestClient.status(&r2) == .ok)
        _ = try NFSTestClient.postOp(&r2)
        #expect(try r2.uint32() == 1)
        #expect(try r2.uint32() == 255)
        #expect(try r2.bool() == true)
        // directories: read, lookup, modify, extend, delete; files: no lookup or delete, execute when the mode says so
        #expect(try await h.client.access(h.root, 0x3f).1 == 0x1f)
        #expect(try await h.client.access(try await h.lookup("f.txt"), 0x3f).1 == 0x2d)
        #expect(try await h.client.access(try await h.lookup("f.txt"), 0x01).1 == 0x01)
    }
}

@Test func volumeUsageErrorsAreReportedAndStaleUsageIsKept() async throws {
    try await Harness.run { (h) async throws in
        await h.device.fail("volumeUsage", with: .deviceGone("serial"))
        #expect(try await h.client.fsstat(h.root) == nil)
        let ok = try await h.client.fsstat(h.root)
        #expect(ok?.total == 64 << 30)
        await h.device.fail("volumeUsage", with: .deviceGone("serial"), times: 5)
        #expect(try await h.client.fsstat(h.root)?.total == 64 << 30)  // within the cache time
    }
}

@Test func statsCountRequestsBytesAndErrors() async throws {
    try await Harness.run { (h) async throws in
        let before = h.server.stats
        await h.device.put("/f", pattern(5000))
        let file = try await h.lookup("f")
        _ = try await h.client.read(file, offset: 0, count: 5000)
        _ = try await h.client.getattr([1, 2, 3])
        let stats = h.server.stats
        #expect(stats.requests >= before.requests + 3)
        #expect(stats.bytesOut >= before.bytesOut + 5000)
        #expect(stats.bytesIn > before.bytesIn)
        #expect(stats.errors == before.errors + 1)  // the handle; the NOENT-less lookups are not errors
        #expect(stats.connections == 1)
        #expect(stats.pendingWrites == 0)
    }
}
