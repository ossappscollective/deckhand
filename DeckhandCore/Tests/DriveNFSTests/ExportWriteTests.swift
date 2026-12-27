import DriveKit
import Foundation
import Testing
@testable import DriveNFS

private func time(_ seconds: UInt32) -> NFSTime { NFSTime(seconds: seconds, nanoseconds: 0) }

// MARK: Write-back

@Test func aCopiedFileIsStagedAndUploadedOnCommit() async throws {
    try await Harness.run { (h) async throws in
        let created = try await h.client.create(h.root, "new.bin", mode: 0o600)
        #expect(created.status == .ok)
        #expect(created.attr?.size == 0)
        #expect(created.attr?.type == 1)
        let file = created.handle
        let data = pattern(300_000)
        var offset = 0
        while offset < data.count {
            let chunk = data.subdata(in: offset..<min(data.count, offset + 100_000))
            let written = try await h.client.write(file, offset: UInt64(offset), chunk)
            #expect(written.status == .ok)
            #expect(written.count == UInt32(chunk.count))
            #expect(written.committed == 0)  // unstable
            #expect(written.wcc.post?.size == UInt64(offset + chunk.count))
            offset += chunk.count
        }
        // nothing is on the device yet, and the file looks complete to the client
        #expect(await h.device.exists("/new.bin") == false)
        #expect(await h.device.count("upload") == 0)
        #expect(try await h.client.getattr(file).1?.size == 300_000)
        #expect(try await h.client.read(file, offset: 100_000, count: 50_000).data == data.subdata(in: 100_000..<150_000))
        #expect(try await h.client.lookup(h.root, "new.bin").attr?.size == 300_000)
        #expect(h.server.stats.pendingWrites == 1)
        let committed = try await h.client.commit(file)
        #expect(committed.0 == .ok)
        #expect(await h.device.data("/new.bin") == data)
        #expect(await h.device.count("upload") == 1)
        #expect(h.server.stats.pendingWrites == 0)
        #expect(try await h.client.getattr(file).1?.size == 300_000)
        #expect(try await h.client.read(file, offset: 299_000, count: 5000).data == data.suffix(1000))
        // the permissions of the create made it to the device
        #expect(await h.device.items["/new.bin"]?.permissions == 0o600)
        // a second commit has nothing to do
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.count("upload") == 1)
    }
}

@Test func writesInAnyOrderLandWhereTheyBelong() async throws {
    try await Harness.run { (h) async throws in
        let file = try await h.client.create(h.root, "ooo.bin").handle
        _ = try await h.client.write(file, offset: 8192, Data(repeating: 0xaa, count: 4096))
        _ = try await h.client.write(file, offset: 0, Data(repeating: 0xbb, count: 4096))
        _ = try await h.client.write(file, offset: 4096, Data(repeating: 0xcc, count: 4096))
        _ = try await h.client.write(file, offset: 20_000, Data("tail".utf8))
        // overlapping rewrite
        _ = try await h.client.write(file, offset: 4000, Data(repeating: 0xdd, count: 200))
        #expect(try await h.client.commit(file).0 == .ok)
        var expected = Data(repeating: 0xbb, count: 4096) + Data(repeating: 0xcc, count: 4096) + Data(repeating: 0xaa, count: 4096)
        expected.replaceSubrange(4000..<4200, with: Data(repeating: 0xdd, count: 200))
        expected += Data(repeating: 0, count: 20_000 - 12_288)
        expected += Data("tail".utf8)
        #expect(await h.device.data("/ooo.bin") == expected)
    }
}

@Test func aFileThatIsNeverCommittedIsUploadedAfterTheWritesStop() async throws {
    try await Harness.run { (h) async throws in
        let file = try await h.client.create(h.root, "idle.bin").handle
        var expected = Data()
        // writes keep arriving for longer than the idle time: nothing may show up on the device under its name meanwhile
        for index in 0..<8 {
            let chunk = pattern(1000, seed: UInt8(index))
            _ = try await h.client.write(file, offset: UInt64(expected.count), chunk)
            expected += chunk
            try await Task.sleep(for: .milliseconds(100))
            #expect(await h.device.exists("/idle.bin") == false, "after write \(index)")
        }
        let uploaded = await h.eventually { await h.device.exists("/idle.bin") }
        #expect(uploaded)
        #expect(await h.device.data("/idle.bin") == expected)
        #expect(await h.device.count("upload") == 1)
        #expect(await h.eventually { h.server.stats.pendingWrites == 0 })
    }
}

@Test func anEmptyCreatedFileIsUploadedToo() async throws {
    try await Harness.run { (h) async throws in
        _ = try await h.client.create(h.root, "touch.txt")
        #expect(await h.eventually { await h.device.exists("/touch.txt") })
        #expect(await h.device.data("/touch.txt") == Data())
    }
}

@Test func stopUploadsWhatWasAcknowledged() async throws {
    let device = FakeDevice()
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    let export = NFSExport(fileSystem: device, rootPath: "/", options: options)
    let server = NFSServer(export: export)
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    let file = try await client.create(root, "pending.bin").handle
    let data = pattern(70_000)
    #expect(try await client.write(file, offset: 0, data).status == .ok)
    let second = try await client.create(root, "second.bin").handle
    #expect(try await client.write(second, offset: 0, Data("two".utf8)).status == .ok)
    #expect(await device.exists("/pending.bin") == false)
    #expect(server.stats.pendingWrites == 2)
    await server.stop()
    #expect(await device.data("/pending.bin") == data)
    #expect(await device.data("/second.bin") == Data("two".utf8))
    #expect(server.stats.pendingWrites == 0)
    client.close()
}

@Test func flushAllUploadsEverythingNow() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        for index in 0..<5 {
            let file = try await h.client.create(h.root, "f\(index)").handle
            _ = try await h.client.write(file, offset: 0, pattern(100, seed: UInt8(index)))
        }
        try await h.server.flushAll()
        for index in 0..<5 { #expect(await h.device.data("/f\(index)") == pattern(100, seed: UInt8(index))) }
        #expect(h.server.stats.pendingWrites == 0)
    }
}

@Test func overwritingInPlaceDownloadsNothingUntilTheUpload() async throws {
    try await Harness.run { (h) async throws in
        let original = pattern(200_000)
        await h.device.put("/o.bin", original)
        let file = try await h.lookup("o.bin")
        await h.device.resetCounters()
        #expect(try await h.client.write(file, offset: 50_000, Data("PATCH-PATCH".utf8)).status == .ok)
        #expect(await h.device.count("read") == 0)
        #expect(await h.device.count("download") == 0)
        #expect(try await h.client.getattr(file).1?.size == 200_000)
        // a read across the patch mixes what was written with what the device holds
        let around = try await h.client.read(file, offset: 49_995, count: 30)
        var expected = original
        expected.replaceSubrange(50_000..<50_011, with: Data("PATCH-PATCH".utf8))
        #expect(around.data == expected.subdata(in: 49_995..<50_025))
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/o.bin") == expected)
        #expect(try await h.client.read(file, offset: 0, count: 200_000).data == expected)
    }
}

@Test func truncatingToZeroThenWritingNeverReadsTheOldContent() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/t.bin", pattern(1 << 20))
        let file = try await h.lookup("t.bin")
        await h.device.resetCounters()
        let truncated = try await h.client.setattr(file, size: 0)
        #expect(truncated.0 == .ok)
        #expect(truncated.1.pre?.size == 1 << 20)
        #expect(truncated.1.post?.size == 0)
        #expect(try await h.client.getattr(file).1?.size == 0)
        #expect(try await h.client.read(file, offset: 0, count: 100).eof)
        _ = try await h.client.write(file, offset: 0, Data("new content".utf8))
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/t.bin") == Data("new content".utf8))
        #expect(await h.device.count("read") == 0)
        #expect(await h.device.count("download") == 0)
    }
}

@Test func truncatingSmallerAndLargerKeepsTheRightBytes() async throws {
    try await Harness.run { (h) async throws in
        let original = pattern(5000)
        await h.device.put("/s.bin", original)
        let file = try await h.lookup("s.bin")
        #expect(try await h.client.setattr(file, size: 100).0 == .ok)
        #expect(try await h.client.getattr(file).1?.size == 100)
        let head = try await h.client.read(file, offset: 0, count: 1000)
        #expect(head.data == original.prefix(100))
        #expect(head.eof)
        // growing again gives zeros, not the bytes that were cut off
        #expect(try await h.client.setattr(file, size: 300).0 == .ok)
        let grown = try await h.client.read(file, offset: 0, count: 1000)
        #expect(grown.data == original.prefix(100) + Data(count: 200))
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/s.bin") == original.prefix(100) + Data(count: 200))
    }
}

@Test func settingTheSizeItAlreadyHasStagesNothing() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/same.bin", pattern(500))
        let file = try await h.lookup("same.bin")
        #expect(try await h.client.setattr(file, size: 500).0 == .ok)
        #expect(h.server.stats.pendingWrites == 0)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await h.device.count("upload") == 0)
    }
}

@Test func syncWritesAreOnTheDeviceBeforeTheReply() async throws {
    try await Harness.run { (h) async throws in
        let file = try await h.client.create(h.root, "sync.bin").handle
        let written = try await h.client.write(file, offset: 0, Data("stable".utf8), stable: 2)
        #expect(written.status == .ok)
        #expect(written.committed == 2)
        #expect(await h.device.data("/sync.bin") == Data("stable".utf8))
    }
}

@Test func theWriteVerifierIsStableWhileTheServerRuns() async throws {
    try await Harness.run { (h) async throws in
        let file = try await h.client.create(h.root, "v.bin").handle
        let a = try await h.client.write(file, offset: 0, Data("a".utf8))
        let b = try await h.client.write(file, offset: 1, Data("b".utf8))
        let c = try await h.client.commit(file)
        #expect(a.verifier == b.verifier)
        #expect(a.verifier == c.1)
        #expect(a.verifier != 0)
    }
}

@Test func aFiveMegabyteCopyArrivesIntact() async throws {
    try await Harness.run { (h) async throws in
        let data = pattern(5 << 20, seed: 9)
        let file = try await h.client.create(h.root, "big.bin").handle
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + (1 << 20))
            let written = try await h.client.write(file, offset: UInt64(offset), data.subdata(in: offset..<end))
            #expect(written.count == UInt32(end - offset))
            offset = end
        }
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/big.bin") == data)
    }
}

// MARK: Creating

@Test func createModesBehaveLikeTheRFC() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/exists.txt", text: "original")
        let existing = try await h.lookup("exists.txt")
        // GUARDED fails on an existing name
        #expect(try await h.client.create(h.root, "exists.txt", how: 1).status == .exist)
        // UNCHECKED opens it as it is
        let open = try await h.client.create(h.root, "exists.txt", how: 0)
        #expect(open.status == .ok)
        #expect(open.handle == existing)
        #expect(open.attr?.size == 8)
        #expect(await h.device.data("/exists.txt") == Data("original".utf8))
        // UNCHECKED with a size of 0 truncates
        let truncated = try await h.client.create(h.root, "exists.txt", how: 0, size: 0)
        #expect(truncated.attr?.size == 0)
        #expect(try await h.client.commit(existing).0 == .ok)
        #expect(await h.device.data("/exists.txt") == Data())
        // EXCLUSIVE: the same verifier again is the same create (a retry), another verifier is a conflict
        let first = try await h.client.create(h.root, "excl.txt", how: 2, verifier: 0x1111)
        #expect(first.status == .ok)
        let again = try await h.client.create(h.root, "excl.txt", how: 2, verifier: 0x1111)
        #expect(again.status == .ok)
        #expect(again.handle == first.handle)
        #expect(try await h.client.create(h.root, "excl.txt", how: 2, verifier: 0x2222).status == .exist)
        // a folder cannot be opened as a file
        await h.device.putDirectory("/adir")
        #expect(try await h.client.create(h.root, "adir", how: 0).status == .isdir)
        // a file cannot be made inside a file, or in a folder that is gone
        #expect(try await h.client.create(existing, "x").status == .notdir)
    }
}

@Test func aFileMadeHereIsSeenByLookupAndListingBeforeItsUpload() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/d/old.txt", text: "x")
        let dir = try await h.lookup("d")
        let file = try await h.client.create(dir, "fresh.txt").handle
        _ = try await h.client.write(file, offset: 0, Data("hello".utf8))
        #expect(try await h.client.lookup(dir, "fresh.txt").handle == file)
        let listing = try await h.client.readdir(dir, plus: true)
        #expect(listing.entries.map(\.name) == [".", "..", "fresh.txt", "old.txt"])
        #expect(listing.entries.first { $0.name == "fresh.txt" }?.attr?.size == 5)
        // and it cannot be created twice, nor can its folder be removed under it
        #expect(try await h.client.create(dir, "fresh.txt").status == .exist)
        #expect(try await h.client.remove(h.root, "d", directory: true).0 == .notEmpty)
        #expect(await h.device.exists("/d/fresh.txt") == false)
    }
}

@Test func removingAFileThatWasNeverUploadedNeverTouchesTheDevice() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        let file = try await h.client.create(h.root, "temp.tmp").handle
        _ = try await h.client.write(file, offset: 0, pattern(1000))
        #expect(try await h.client.remove(h.root, "temp.tmp").0 == .ok)
        #expect(try await h.client.getattr(file).0 == .stale)
        #expect(try await h.client.lookup(h.root, "temp.tmp").status == .noent)
        #expect(h.server.stats.pendingWrites == 0)
        try await h.server.flushAll()
        #expect(await h.device.count("upload") == 0)
        #expect(await h.device.count("remove") == 0)
        #expect(await h.device.exists("/temp.tmp") == false)
    }
}

@Test func renamingAFileThatWasNeverUploadedUploadsItUnderTheNewNameOnly() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        // the way editors save: write a temporary file, then rename it over the real one
        await h.device.put("/doc.txt", text: "old version")
        let temp = try await h.client.create(h.root, ".doc.txt.tmp123").handle
        _ = try await h.client.write(temp, offset: 0, Data("new version".utf8))
        #expect(try await h.client.rename(h.root, ".doc.txt.tmp123", h.root, "doc.txt") == .ok)
        try await h.server.flushAll()
        #expect(await h.device.data("/doc.txt") == Data("new version".utf8))
        #expect(await h.device.exists("/.doc.txt.tmp123") == false)
        #expect(await h.device.uploads.map(\.path) == ["/doc.txt"])
        #expect(try await h.client.getattr(temp).0 == .ok)
        #expect(try await h.client.read(temp, offset: 0, count: 100).data == Data("new version".utf8))
    }
}

// MARK: Folders

@Test func mkdirRmdirAndRemove() async throws {
    try await Harness.run { (h) async throws in
        let made = try await h.client.mkdir(h.root, "photos")
        #expect(made.status == .ok)
        #expect(made.attr?.type == 2)
        #expect(await h.device.items["/photos"]?.kind == .directory)
        #expect(made.dirWcc.pre != nil)
        #expect(made.dirWcc.post != nil)
        #expect(made.dirWcc.post?.mtime != made.dirWcc.pre?.mtime)
        #expect(try await h.client.mkdir(h.root, "photos").status == .exist)
        // a file in it makes it non-empty, for the device (a file there) and for us (an uploaded file)
        await h.device.put("/photos/a.jpg", text: "x")
        let dir = made.handle
        #expect(try await h.client.remove(h.root, "photos", directory: true).0 == .notEmpty)
        #expect(try await h.client.remove(h.root, "photos").0 == .isdir)
        #expect(try await h.client.remove(dir, "a.jpg", directory: true).0 == .notdir)
        let removed = try await h.client.remove(dir, "a.jpg")
        #expect(removed.0 == .ok)
        #expect(removed.1.post != nil)
        #expect(try await h.client.remove(dir, "a.jpg").0 == .noent)
        #expect(try await h.client.remove(h.root, "photos", directory: true).0 == .ok)
        #expect(await h.device.exists("/photos") == false)
        #expect(try await h.client.getattr(dir).0 == .stale)
        // a folder inside a file name is not a folder
        #expect(try await h.client.mkdir(try await h.client.create(h.root, "f").handle, "x").status == .notdir)
    }
}

@Test func deviceErrorsOnChangesMapToNFSErrors() async throws {
    try await Harness.run { (h) async throws in
        await h.device.fail("makeDirectory", with: .permissionDenied("/"))
        #expect(try await h.client.mkdir(h.root, "a").status == .acces)
        await h.device.fail("makeDirectory", with: .noSpace)
        #expect(try await h.client.mkdir(h.root, "a").status == .nospc)
        await h.device.fail("makeDirectory", with: .deviceGone("serial"))
        #expect(try await h.client.mkdir(h.root, "a").status == .io)
        await h.device.fail("makeDirectory", with: .failed("something odd"))
        #expect(try await h.client.mkdir(h.root, "a").status == .io)
        #expect(try await h.client.mkdir(h.root, "a").status == .ok)
        await h.device.put("/f", text: "x")
        await h.device.fail("remove", with: .permissionDenied("/f"))
        #expect(try await h.client.remove(h.root, "f").0 == .acces)
        #expect(try await h.client.lookup(h.root, "f").status == .ok)
        await h.device.fail("remove", with: .alreadyExists("/f"))
        #expect(try await h.client.remove(h.root, "f").0 == .exist)
        await h.device.fail("remove", with: .notADirectory("/f"))
        #expect(try await h.client.remove(h.root, "f").0 == .notdir)
        await h.device.fail("remove", with: .isADirectory("/f"))
        #expect(try await h.client.remove(h.root, "f").0 == .isdir)
        await h.device.fail("remove", with: .notEmpty("/f"))
        #expect(try await h.client.remove(h.root, "f").0 == .notEmpty)
    }
}

@Test func removingAFolderThatOnlyHoldsTheFilesOfTheMacWorks() async throws {
    try await Harness.run { (h) async throws in
        // the device has leftovers the listing hides: an AppleDouble file, a silly rename
        await h.device.put("/gone/._x.txt", text: "x")
        await h.device.put("/gone/.DS_Store", text: "x")
        let dir = try await h.lookup("gone")
        #expect(try await h.client.readdir(dir, plus: false).entries.map(\.name) == [".", ".."])
        #expect(try await h.client.remove(h.root, "gone", directory: true).0 == .ok)
        #expect(await h.device.exists("/gone") == false)
        // but a folder with a real file is not emptied
        await h.device.put("/keep/._x", text: "x")
        await h.device.put("/keep/real.txt", text: "x")
        #expect(try await h.client.remove(h.root, "keep", directory: true).0 == .notEmpty)
        #expect(await h.device.exists("/keep/._x"))
    }
}

// MARK: Rename

@Test func renameKeepsTheHandlesOfFilesAndFolders() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/d1/sub/f.txt", text: "contents")
        await h.device.put("/x.txt", text: "x")
        let sub = try await h.lookup("d1/sub")
        let file = try await h.lookup("d1/sub/f.txt")
        let x = try await h.lookup("x.txt")
        let id = try await h.client.getattr(x).1?.fileid
        #expect(try await h.client.rename(h.root, "x.txt", h.root, "y.txt") == .ok)
        #expect(try await h.client.getattr(x).1?.fileid == id)
        #expect(try await h.client.lookup(h.root, "y.txt").handle == x)
        #expect(try await h.client.lookup(h.root, "x.txt").status == .noent)
        #expect(await h.device.exists("/y.txt"))
        #expect(await h.device.exists("/x.txt") == false)
        // a folder: what is below keeps working under the new path
        #expect(try await h.client.rename(h.root, "d1", h.root, "d2") == .ok)
        #expect(try await h.client.read(file, offset: 0, count: 100).data == Data("contents".utf8))
        #expect(try await h.client.getattr(sub).0 == .ok)
        #expect(await h.device.data("/d2/sub/f.txt") == Data("contents".utf8))
        #expect(try await h.client.lookup(h.root, "d1").status == .noent)
        #expect(try await h.client.lookup(try await h.lookup("d2"), "sub").handle == sub)
        // across folders
        await h.device.putDirectory("/other")
        let other = try await h.lookup("other")
        #expect(try await h.client.rename(sub, "f.txt", other, "moved.txt") == .ok)
        #expect(try await h.client.getattr(file).0 == .ok)
        #expect(await h.device.data("/other/moved.txt") == Data("contents".utf8))
        let wcc = try await h.client.setattr(file, mode: 0o640)
        #expect(wcc.0 == .ok)
        #expect(await h.device.items["/other/moved.txt"]?.permissions == 0o640)
    }
}

@Test func renameOverAnExistingNameReplacesIt() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/a.txt", text: "AAA")
        await h.device.put("/b.txt", text: "BBB")
        await h.device.putDirectory("/emptydir")
        await h.device.put("/fulldir/x", text: "x")
        await h.device.putDirectory("/srcdir")
        await h.device.putDirectory("/srcdir2")
        let a = try await h.lookup("a.txt")
        let b = try await h.lookup("b.txt")
        #expect(try await h.client.rename(h.root, "a.txt", h.root, "b.txt") == .ok)
        #expect(await h.device.data("/b.txt") == Data("AAA".utf8))
        #expect(await h.device.exists("/a.txt") == false)
        #expect(try await h.client.getattr(b).0 == .stale)
        #expect(try await h.client.getattr(a).0 == .ok)
        // a file over a folder, a folder over a file
        #expect(try await h.client.rename(h.root, "b.txt", h.root, "emptydir") == .isdir)
        #expect(try await h.client.rename(h.root, "srcdir", h.root, "b.txt") == .notdir)
        // a folder over an empty folder, and over a full one
        #expect(try await h.client.rename(h.root, "srcdir", h.root, "emptydir") == .ok)
        #expect(await h.device.exists("/srcdir") == false)
        #expect(try await h.client.rename(h.root, "srcdir2", h.root, "fulldir") == .notEmpty)
        // itself, a missing name, and a folder into its own subtree
        #expect(try await h.client.rename(h.root, "b.txt", h.root, "b.txt") == .ok)
        #expect(try await h.client.rename(h.root, "nope", h.root, "z") == .noent)
        await h.device.putDirectory("/tree/inner")
        let inner = try await h.lookup("tree/inner")
        #expect(try await h.client.rename(h.root, "tree", inner, "t") == .inval)
        #expect(await h.device.exists("/tree/inner"))
    }
}

@Test func renamingAFolderUploadsTheFilesWaitingInsideItFirst() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.putDirectory("/album")
        let dir = try await h.lookup("album")
        let file = try await h.client.create(dir, "new.jpg").handle
        _ = try await h.client.write(file, offset: 0, pattern(4000))
        #expect(try await h.client.rename(h.root, "album", h.root, "holiday") == .ok)
        #expect(await h.device.data("/holiday/new.jpg") == pattern(4000))
        #expect(await h.device.exists("/album") == false)
        #expect(h.server.stats.pendingWrites == 0)
    }
}

@Test func renameOfAFileWithPendingChangesFlushesBeforeTheMove() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/e.txt", text: "old old old")
        let file = try await h.lookup("e.txt")
        _ = try await h.client.write(file, offset: 0, Data("NEW".utf8))
        #expect(try await h.client.rename(h.root, "e.txt", h.root, "f.txt") == .ok)
        #expect(await h.device.data("/f.txt") == Data("NEW old old".utf8))
        #expect(await h.device.exists("/e.txt") == false)
    }
}

@Test func openFilesThatAreRemovedAreRenamedAwayAndKeepWorking() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/open.txt", text: "still readable")
        let file = try await h.lookup("open.txt")
        // the client renames to .nfs.xxx before removing a file it still has open
        #expect(try await h.client.rename(h.root, "open.txt", h.root, ".nfs.0001.0002") == .ok)
        #expect(try await h.client.lookup(h.root, "open.txt").status == .noent)
        #expect(try await h.client.read(file, offset: 0, count: 100).data == Data("still readable".utf8))
        #expect(try await h.client.lookup(h.root, ".nfs.0001.0002").handle == file)
        // it is never listed, and the name is free for a new file
        #expect(try await h.client.readdir(h.root, plus: false).entries.map(\.name).contains(".nfs.0001.0002") == false)
        let fresh = try await h.client.create(h.root, "open.txt")
        #expect(fresh.status == .ok)
        #expect(fresh.handle != file)
        // the client's last close removes it
        #expect(try await h.client.remove(h.root, ".nfs.0001.0002").0 == .ok)
        #expect(try await h.client.getattr(file).0 == .stale)
        #expect(await h.device.paths().contains { $0.contains(".nfs.") } == false)
    }
}

@Test func silentRenamesLeftBehindAreRemovedWhenTheServerStops() async throws {
    let device = FakeDevice()
    await device.put("/open.txt", text: "x")
    let server = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults))
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    #expect(try await client.rename(root, "open.txt", root, ".nfs.dead.beef") == .ok)
    #expect(await device.paths().contains("/.nfs.dead.beef"))
    await server.stop()
    #expect(await device.paths() == ["/"])
    client.close()
}

// MARK: Files of macOS

@Test func theFilesOfMacOSLiveInMemoryAndNeverReachTheDevice() async throws {
    try await Harness.run { (h) async throws in
        await h.device.putDirectory("/DCIM")
        let dcim = try await h.lookup("DCIM")
        await h.device.resetCounters()
        // AppleDouble, .DS_Store, a Spotlight folder with files in it
        for name in ["._photo.jpg", ".DS_Store", ".localized", ".fseventsd"] {
            let created = try await h.client.create(dcim, name)
            #expect(created.status == .ok, "\(name)")
            let written = try await h.client.write(created.handle, offset: 0, Data("junk of \(name)".utf8))
            #expect(written.status == .ok)
            #expect(try await h.client.commit(created.handle).0 == .ok)
        }
        let spotlight = try await h.client.mkdir(h.root, ".Spotlight-V100")
        #expect(spotlight.status == .ok)
        let inside = try await h.client.create(spotlight.handle, "store.db")
        #expect(inside.status == .ok)
        _ = try await h.client.write(inside.handle, offset: 0, pattern(5000))
        let trashes = try await h.client.mkdir(h.root, ".Trashes")
        #expect(try await h.client.mkdir(trashes.handle, "501").status == .ok)
        // they behave as files: they can be read, listed, looked up, changed and removed
        let dsStore = try await h.client.lookup(dcim, ".DS_Store")
        #expect(try await h.client.read(dsStore.handle, offset: 0, count: 100).data == Data("junk of .DS_Store".utf8))
        #expect(try await h.client.getattr(dsStore.handle).1?.size == 17)
        #expect(try await h.client.read(inside.handle, offset: 1000, count: 100).data == pattern(5000).subdata(in: 1000..<1100))
        let listing = try await h.client.readdir(dcim, plus: true)
        #expect(listing.entries.map(\.name).sorted() == [".", "..", ".DS_Store", "._photo.jpg", ".fseventsd", ".localized"])
        #expect(try await h.client.setattr(dsStore.handle, size: 4).0 == .ok)
        #expect(try await h.client.read(dsStore.handle, offset: 0, count: 100).data == Data("junk".utf8))
        #expect(try await h.client.rename(dcim, "._photo.jpg", dcim, "._renamed.jpg") == .ok)
        #expect(try await h.client.remove(dcim, ".localized").0 == .ok)
        #expect(try await h.client.lookup(dcim, ".localized").status == .noent)
        // nothing of it was ever sent to the device
        for operation in ["upload", "makeDirectory", "remove", "move", "setModified", "setPermissions"] {
            #expect(await h.device.count(operation) == 0, "\(operation)")
        }
        try await h.server.flushAll()
        #expect(await h.device.paths() == ["/", "/DCIM"])
        #expect(h.server.stats.pendingWrites == 0)
        // a non-empty junk folder cannot be removed, an empty one can
        #expect(try await h.client.remove(h.root, ".Trashes", directory: true).0 == .notEmpty)
        #expect(try await h.client.remove(trashes.handle, "501", directory: true).0 == .ok)
        #expect(try await h.client.remove(h.root, ".Trashes", directory: true).0 == .ok)
    }
}

@Test func theFilesOfMacOSOnTheDeviceAreNotShown() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/.DS_Store", text: "on the device")
        await h.device.put("/._x", text: "on the device")
        await h.device.put("/real.txt", text: "real")
        #expect(try await h.client.lookup(h.root, ".DS_Store").status == .noent)
        #expect(try await h.client.readdir(h.root, plus: false).entries.map(\.name) == [".", "..", ".metadata_never_index", "real.txt"])
        // creating one makes it ours, and leaves the device's own alone
        let created = try await h.client.create(h.root, ".DS_Store")
        #expect(created.status == .ok)
        #expect(try await h.client.getattr(created.handle).1?.size == 0)
        #expect(await h.device.data("/.DS_Store") == Data("on the device".utf8))
    }
}

@Test func junkOverlayQuotaIsEnforcedAndNothingSurvivesARestart() async throws {
    var options = Harness.defaults
    options.overlayQuota = 10_000
    let device = FakeDevice()
    let export = NFSExport(fileSystem: device, rootPath: "/", options: options)
    let server = NFSServer(export: export)
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    let file = try await client.create(root, "._big").handle
    #expect(try await client.write(file, offset: 0, pattern(8000)).status == .ok)
    #expect(try await client.write(file, offset: 8000, pattern(8000)).status == .nospc)
    let other = try await client.create(root, "._other").handle
    #expect(try await client.write(other, offset: 0, pattern(3000)).status == .nospc)
    #expect(try await client.remove(root, "._big").0 == .ok)
    #expect(try await client.write(other, offset: 0, pattern(3000)).status == .ok)
    client.close()
    await server.stop()
    #expect(await device.paths() == ["/"])
}

@Test func theNeverIndexFileKeepsSpotlightAwayAndCanBeTurnedOff() async throws {
    try await Harness.run { (h) async throws in
        let found = try await h.client.lookup(h.root, ".metadata_never_index")
        #expect(found.status == .ok)
        #expect(found.attr?.size == 0)
        #expect(found.attr?.type == 1)
        #expect(try await h.client.read(found.handle, offset: 0, count: 10).eof)
        #expect(try await h.client.remove(h.root, ".metadata_never_index").0 == .acces)
        #expect(try await h.client.rename(h.root, ".metadata_never_index", h.root, "._x") == .acces)
        #expect(await h.device.exists("/.metadata_never_index") == false)
    }
    try await Harness.run(options: Harness.tuned { $0.exposeNeverIndex = false }) { (h) async throws in
        #expect(try await h.client.lookup(h.root, ".metadata_never_index").status == .noent)
        #expect(try await h.client.readdir(h.root, plus: false).entries.map(\.name) == [".", ".."])
    }
}

@Test func renamesCannotCrossBetweenTheDeviceAndTheMacsOwnFiles() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/real.txt", text: "x")
        _ = try await h.client.create(h.root, "._junk")
        #expect(try await h.client.rename(h.root, "real.txt", h.root, "._junk2") == .xdev)
        #expect(try await h.client.rename(h.root, "._junk", h.root, "real2.txt") == .xdev)
        #expect(await h.device.exists("/real.txt"))
    }
}

// MARK: Failures

@Test func aFailedUploadIsReportedOnCommitAndOnGetattrUntilItWorks() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        let file = try await h.client.create(h.root, "fail.bin").handle
        _ = try await h.client.write(file, offset: 0, pattern(2000))
        await h.device.fail("upload", with: .noSpace, times: 2)
        #expect(try await h.client.commit(file).0 == .nospc)
        // the data is kept, readable, and the error does not vanish
        #expect(try await h.client.getattr(file).0 == .nospc)
        #expect(try await h.client.read(file, offset: 0, count: 2000).data == pattern(2000))
        #expect(try await h.client.commit(file).0 == .nospc)
        #expect(h.server.stats.pendingWrites == 1)
        // the device recovers: the next commit uploads and the file is fine
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(try await h.client.getattr(file).0 == .ok)
        #expect(await h.device.data("/fail.bin") == pattern(2000))
        #expect(h.server.stats.pendingWrites == 0)
        // more writes after a failure are still taken
        await h.device.fail("upload", with: .deviceGone("serial"))
        _ = try await h.client.write(file, offset: 0, Data("x".utf8))
        #expect(try await h.client.commit(file).0 == .io)
        #expect(try await h.client.write(file, offset: 1, Data("y".utf8)).status == .ok)
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/fail.bin")?.prefix(2) == Data("xy".utf8))
    }
}

@Test func theIdleFlushRetriesAFailingUploadAFewTimesOnly() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .milliseconds(100)
    options.maxAutomaticUploadAttempts = 3
    try await Harness.run(options: options) { (h) async throws in
        await h.device.fail("upload", with: .deviceGone("serial"), times: 1000)
        let file = try await h.client.create(h.root, "retry.bin").handle
        _ = try await h.client.write(file, offset: 0, pattern(100))
        try await Task.sleep(for: .seconds(3))
        let attempts = await h.device.count("upload")
        #expect(attempts == 3)
        #expect(try await h.client.getattr(file).0 == .io)
        #expect(h.server.stats.pendingWrites == 1)
        // a flush on request still tries, and when the device is back everything lands
        await h.device.fail("upload", with: .deviceGone("serial"), times: 0)
        #expect(try await h.client.commit(file).0 == .io)
        #expect(await h.device.count("upload") == 4)
    }
}

@Test func stoppingWithAFailingDeviceKeepsTheDataAndSaysSo() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    let device = FakeDevice()
    let export = NFSExport(fileSystem: device, rootPath: "/", options: options)
    let server = NFSServer(export: export)
    let client = try NFSTestClient(port: try await server.start())
    let root = try await client.mount().handle
    let file = try await client.create(root, "kept.bin").handle
    _ = try await client.write(file, offset: 0, pattern(100))
    await device.fail("upload", with: .deviceGone("serial"), times: 1)
    await #expect(throws: (any Error).self) { try await server.flushAll() }
    #expect(server.stats.pendingWrites == 1)
    try await server.flushAll()
    #expect(await device.data("/kept.bin") == pattern(100))
    client.close()
    await server.stop()
}

@Test func aServerThatStopsWithDataItCouldNotSendLeavesNoStagingFileOpen() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    let device = FakeDevice()
    let export = NFSExport(fileSystem: device, rootPath: "/", options: options)
    let server = NFSServer(export: export)
    let client = try NFSTestClient(port: try await server.start())
    defer { client.close() }
    let root = try await client.mount().handle
    for name in ["a.bin", "b.bin", "c.bin"] {
        let file = try await client.create(root, name).handle
        _ = try await client.write(file, offset: 0, pattern(100))
    }
    #expect(await export.openStagingFiles == 3)
    await device.fail("upload", with: .deviceGone("serial"), times: 1000)
    await server.stop()
    #expect(server.stats.pendingWrites == 3)
    #expect(await export.openStagingFiles == 0)
}

// MARK: Duplicates

@Test func aRetransmittedCreateRunsOnce() async throws {
    try await Harness.run { (h) async throws in
        var args = XDRWriter()
        args.fileHandle(h.root)
        args.string("once.txt")
        args.uint32(1)  // GUARDED: a second run would say EXIST
        args.append(NFSTestClient.sattr(mode: 0o644))
        let xid = h.client.freshXid()
        let call = RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 8, args: args))
        try await h.client.sendRaw(call)
        try await h.client.sendRaw(call)
        let first = try NFSTestClient.parseReply(try #require(try await h.client.readRecord()))
        let second = try NFSTestClient.parseReply(try #require(try await h.client.readRecord()))
        var r1 = first.body
        var r2 = second.body
        #expect(try NFSTestClient.status(&r1) == .ok)
        #expect(try NFSTestClient.status(&r2) == .ok)
        #expect(h.server.stats.duplicates == 1)
        // the same call with a new xid is a new call
        try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: h.client.freshXid(), program: 100003, version: 3, procedure: 8, args: args)))
        var r3 = try NFSTestClient.parseReply(try #require(try await h.client.readRecord())).body
        #expect(try NFSTestClient.status(&r3) == .exist)
    }
}

@Test func aRetransmittedRemoveAnswersTheSameAndRemovesOnce() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/victim.txt", text: "x")
        _ = try await h.lookup("victim.txt")
        var args = XDRWriter()
        args.fileHandle(h.root)
        args.string("victim.txt")
        let xid = h.client.freshXid()
        let call = RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 12, args: args))
        try await h.client.sendRaw(call)
        let first = try await h.client.readRecord()
        try await h.client.sendRaw(call)
        let second = try await h.client.readRecord()
        #expect(first == second)
        var r = try NFSTestClient.parseReply(try #require(first)).body
        #expect(try NFSTestClient.status(&r) == .ok)
        #expect(await h.device.count("remove") == 1)
        // and a duplicate that arrives while the first is still running waits for it
        await h.device.put("/slow.txt", text: "x")
        _ = try await h.lookup("slow.txt")
        await h.device.delay("remove", .milliseconds(300))
        var slowArgs = XDRWriter()
        slowArgs.fileHandle(h.root)
        slowArgs.string("slow.txt")
        let slowXid = h.client.freshXid()
        let slowCall = RecordAssembler.frame(NFSTestClient.callBytes(xid: slowXid, program: 100003, version: 3, procedure: 12, args: slowArgs))
        try await h.client.sendRaw(slowCall)
        try await Task.sleep(for: .milliseconds(50))
        try await h.client.sendRaw(slowCall)
        let a = try await h.client.readRecord()
        let b = try await h.client.readRecord()
        #expect(a == b)
        #expect(await h.device.count("remove") == 2)
    }
}

// MARK: Attributes set by clients

@Test func setattrChangesModeAndTimeOnTheDevice() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/a.txt", text: "x")
        await h.device.putDirectory("/d")
        let file = try await h.lookup("a.txt")
        let result = try await h.client.setattr(file, mode: 0o600, mtime: time(1_600_000_000))
        #expect(result.0 == .ok)
        #expect(result.1.post?.mtime == time(1_600_000_000))
        #expect(await h.device.items["/a.txt"]?.permissions == 0o600)
        #expect(await h.device.items["/a.txt"]?.modified == Date(timeIntervalSince1970: 1_600_000_000))
        let dir = try await h.lookup("d")
        #expect(try await h.client.setattr(dir, mtime: time(1_500_000_000)).0 == .ok)
        #expect(await h.device.items["/d"]?.modified == Date(timeIntervalSince1970: 1_500_000_000))
        // sizes cannot be set on a folder
        #expect(try await h.client.setattr(dir, size: 0).0 == .isdir)
        // owner and group are accepted and ignored
        var args = XDRWriter()
        args.fileHandle(file)
        args.bool(false)
        args.bool(true)
        args.uint32(0)
        args.bool(true)
        args.uint32(0)
        args.bool(false)
        args.uint32(0)
        args.uint32(0)
        args.bool(false)
        var r = try await h.client.run(.setattr, args)
        #expect(try NFSTestClient.status(&r) == .ok)
    }
}

@Test func aModificationTimeSetAfterTheWritesIsTheOneUploaded() async throws {
    try await Harness.run { (h) async throws in
        // cp -p: write, then set the time
        let file = try await h.client.create(h.root, "p.bin").handle
        _ = try await h.client.write(file, offset: 0, Data("data".utf8))
        #expect(try await h.client.setattr(file, mode: 0o640, mtime: time(1_234_567_890)).0 == .ok)
        #expect(try await h.client.getattr(file).1?.mtime == time(1_234_567_890))
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.items["/p.bin"]?.modified == Date(timeIntervalSince1970: 1_234_567_890))
        #expect(await h.device.items["/p.bin"]?.permissions == 0o640)
        #expect(try await h.client.getattr(file).1?.mtime == time(1_234_567_890))
    }
}

@Test func setattrWithAGuardChecksTheChangeTime() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/g.txt", text: "x", modified: Date(timeIntervalSince1970: 1_700_000_000))
        let file = try await h.lookup("g.txt")
        #expect(try await h.client.setattr(file, mode: 0o600, guardCtime: time(1)).0 == .notSync)
        #expect(await h.device.items["/g.txt"]?.permissions == 0o644)
        #expect(try await h.client.setattr(file, mode: 0o600, guardCtime: time(1_700_000_000)).0 == .ok)
        #expect(await h.device.items["/g.txt"]?.permissions == 0o600)
    }
}

@Test func writesToFoldersAndHugeOffsetsAreRefused() async throws {
    try await Harness.run { (h) async throws in
        #expect(try await h.client.write(h.root, offset: 0, Data("x".utf8)).status == .isdir)
        let file = try await h.client.create(h.root, "f").handle
        #expect(try await h.client.write(file, offset: 1 << 63, Data("x".utf8)).status == .fbig)
        #expect(try await h.client.setattr(file, size: 1 << 63).0 == .fbig)
    }
}

// MARK: Read-only

@Test func aReadOnlyExportRefusesEveryChange() async throws {
    try await Harness.run(options: Harness.tuned { $0.readOnly = true }) { (h) async throws in
        await h.device.put("/a.txt", text: "hello", permissions: 0o666)
        await h.device.putDirectory("/d")
        let file = try await h.lookup("a.txt")
        #expect(try await h.client.read(file, offset: 0, count: 10).data == Data("hello".utf8))
        let attr = try await h.client.getattr(file).1
        #expect((attr?.mode ?? 1) & 0o222 == 0)
        #expect(try await h.client.access(file, 0x3f).1 & 0x0c == 0)
        #expect(try await h.client.access(h.root, 0x3f).1 & 0x1c == 0)
        #expect(try await h.client.create(h.root, "n").status == .rofs)
        #expect(try await h.client.mkdir(h.root, "n").status == .rofs)
        #expect(try await h.client.write(file, offset: 0, Data("x".utf8)).status == .rofs)
        #expect(try await h.client.commit(file).0 == .rofs)
        #expect(try await h.client.setattr(file, size: 0).0 == .rofs)
        #expect(try await h.client.setattr(file, mode: 0o600).0 == .rofs)
        #expect(try await h.client.remove(h.root, "a.txt").0 == .rofs)
        #expect(try await h.client.remove(h.root, "d", directory: true).0 == .rofs)
        #expect(try await h.client.rename(h.root, "a.txt", h.root, "b.txt") == .rofs)
        #expect(await h.device.data("/a.txt") == Data("hello".utf8))
        for operation in ["upload", "makeDirectory", "remove", "move", "setModified", "setPermissions"] {
            #expect(await h.device.count(operation) == 0, "\(operation)")
        }
    }
}

// MARK: Concurrency

@Test func manyClientsCreatingFilesAtOnceDoNotCollide() async throws {
    try await Harness.run { (h) async throws in
        let clients = try (0..<4).map { _ in try NFSTestClient(port: h.port) }
        defer { clients.forEach { $0.close() } }
        for client in clients { _ = try await client.mount() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, client) in clients.enumerated() {
                group.addTask {
                    for number in 0..<25 {
                        let created = try await client.create(h.root, "c\(index)-\(number).txt")
                        guard created.status == .ok else { throw NFSTestClient.Failure(description: "create: \(created.status)") }
                        _ = try await client.write(created.handle, offset: 0, Data("from \(index) #\(number)".utf8))
                        _ = try await client.commit(created.handle)
                        // and everybody fights over one name
                        _ = try await client.create(h.root, "shared-\(number)", how: 1)
                    }
                }
            }
            try await group.waitForAll()
        }
        for index in 0..<4 {
            for number in 0..<25 {
                #expect(await h.device.data("/c\(index)-\(number).txt") == Data("from \(index) #\(number)".utf8))
            }
        }
        let names = try await h.client.readAll(h.root, plus: false).names
        #expect(names.filter { $0.hasPrefix("shared-") }.count == 25)
        #expect(Set(names).count == names.count)
    }
}

@Test func callsInFlightPerConnectionAreBounded() async throws {
    try await Harness.run(inFlight: 2) { (h) async throws in
        await h.device.put("/big.bin", Data(count: 4 << 20))
        let file = try await h.lookup("big.bin")
        await h.device.delay("read", .milliseconds(80))
        await h.device.resetCounters()
        var xids: [UInt32] = []
        for index in 0..<10 {
            var args = XDRWriter()
            args.fileHandle(file)
            args.uint64(UInt64(index) * (400 << 10))
            args.uint32(4096)
            let xid = h.client.freshXid()
            xids.append(xid)
            try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 6, args: args)))
        }
        var seen = Set<UInt32>()
        for _ in 0..<10 { seen.insert(try NFSTestClient.parseReply(try #require(try await h.client.readRecord())).xid) }
        #expect(seen == Set(xids))
        #expect(await h.device.count("read") == 10)
        #expect(await h.device.peak <= 2)
    }
}

@Test func aSlowUploadAnswersTryAgainAndFinishesInTheBackground() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    options.commitPatience = .milliseconds(150)
    try await Harness.run(options: options) { (h) async throws in
        await h.device.delay("upload", .milliseconds(700))
        let file = try await h.client.create(h.root, "slow.bin").handle
        _ = try await h.client.write(file, offset: 0, pattern(5000))
        #expect(try await h.client.commit(file).0 == .jukebox)
        // asking again joins the upload that is running instead of starting another
        #expect(try await h.client.commit(file).0 == .jukebox)
        #expect(await h.eventually { await h.device.exists("/slow.bin") })
        #expect(await h.eventually { (try? await h.client.commit(file).0) == .ok })
        #expect(await h.device.count("upload") == 1)
        #expect(await h.device.data("/slow.bin") == pattern(5000))
        // a failure that happens while the client is told to wait is reported when it asks again
        await h.device.fail("upload", with: .noSpace)
        _ = try await h.client.write(file, offset: 0, Data("zz".utf8))
        let first = try await h.client.commit(file).0
        #expect(first == .jukebox)
        #expect(await h.eventually { (try? await h.client.commit(file).0) == .nospc || h.server.stats.pendingWrites == 0 })
    }
}

@Test func nfsMountArgumentsAreTheVerifiedRecipe() {
    let args = NFSMount.arguments(port: 51234, mountPoint: "/Users/me/Drives/Pixel 8")
    #expect(args.count == 4)
    #expect(args[0] == "-o")
    #expect(args[2] == "127.0.0.1:/")
    #expect(args[3] == "/Users/me/Drives/Pixel 8")
    let options = Set(args[1].split(separator: ",").map(String.init))
    for required in ["vers=3", "tcp", "port=51234", "mountport=51234", "noresvport", "locallocks", "soft", "intr", "mutejukebox", "rsize=1048576", "wsize=1048576"] {
        #expect(options.contains(required), "\(required)")
    }
    #expect(!options.contains("resvport") && !options.contains("nobrowse") && !options.contains("rdonly"))
    var other = NFSMount.Options()
    other.readOnly = true
    other.browsable = false
    other.soft = false
    let changed = Set(NFSMount.arguments(port: 1, mountPoint: "/x", options: other)[1].split(separator: ",").map(String.init))
    #expect(changed.contains("rdonly") && changed.contains("nobrowse") && changed.contains("hard") && !changed.contains("soft"))
}

// MARK: A client that sends a buffer again

// A client that got "try again" (NFS3ERR_JUKEBOX) for a COMMIT, because the upload of a big file takes longer than the patience,
// sends its last buffer again. That write used to stage the file again, download all of it from the device to fill the holes and
// upload it whole, which was longer than the patience again: the copy of a 130 MB file went on for ten minutes.

@Test func aBufferSentAgainAfterTheUploadChangesNothing() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        let content = pattern(300_000)
        let file = try await h.client.create(h.root, "big.zip").handle
        for start in stride(from: 0, to: content.count, by: 100_000) {
            _ = try await h.client.write(file, offset: UInt64(start), content.subdata(in: start..<min(content.count, start + 100_000)))
        }
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.data("/big.zip") == content)
        await h.device.resetCounters()

        let last = content.subdata(in: 200_000..<300_000)
        #expect(try await h.client.write(file, offset: 200_000, last).status == .ok)
        #expect(try await h.client.commit(file).0 == .ok)
        try await h.server.flushAll()
        #expect(h.server.stats.pendingWrites == 0)
        #expect(await h.device.count("upload") == 0)
        // the device is read where the buffer lies, to see that it is the same (a few blocks): the file is not downloaded
        #expect(await h.device.count("read") <= 3)
        #expect(await h.device.count("download") == 0)
        #expect(try await h.client.read(file, offset: 0, count: 300_000).data == content)
    }
}

@Test func aBufferSentAgainWhileTheFileUploadsLeavesItClean() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        let content = pattern(200_000)
        let file = try await h.client.create(h.root, "slow.zip").handle
        _ = try await h.client.write(file, offset: 0, content)
        await h.device.delay("upload", .milliseconds(400))
        let commit = Task { try await h.client.commit(file) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await h.client.write(file, offset: 100_000, content.subdata(in: 100_000..<200_000)).status == .ok)
        #expect(try await commit.value.0 == .ok)
        #expect(h.server.stats.pendingWrites == 0)
        #expect(await h.device.uploads.count == 1)
        #expect(await h.device.data("/slow.zip") == content)
    }
}

@Test func aWriteThatChangesBytesAfterTheUploadIsUploadedAgain() async throws {
    var options = Harness.defaults
    options.idleFlushDelay = .seconds(60)
    try await Harness.run(options: options) { (h) async throws in
        let content = pattern(200_000)
        let file = try await h.client.create(h.root, "edit.bin").handle
        _ = try await h.client.write(file, offset: 0, content)
        #expect(try await h.client.commit(file).0 == .ok)
        var edited = content
        edited.replaceSubrange(150_000..<150_010, with: Data("0123456789".utf8))
        // the bytes before and after are the same as the device holds, and the ones in the middle are not
        #expect(try await h.client.write(file, offset: 149_990, edited.subdata(in: 149_990..<150_020)).status == .ok)
        #expect(try await h.client.commit(file).0 == .ok)
        #expect(await h.device.uploads.count == 2)
        #expect(await h.device.data("/edit.bin") == edited)
    }
}
