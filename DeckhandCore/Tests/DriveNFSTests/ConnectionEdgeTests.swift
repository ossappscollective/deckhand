import Darwin
import DriveKit
import Foundation
import Testing
@testable import DriveNFS

// What a client can do to a connection that the others do not cover: leave in the middle of a call, send a call in pieces, and the
// size of the fragments the server answers with (RFC 5531 section 11).

private func writeCall(_ h: Harness, handle: [UInt8], offset: UInt64, _ data: Data, xid: UInt32) -> [UInt8] {
    var args = XDRWriter()
    args.fileHandle(handle)
    args.uint64(offset)
    args.uint32(UInt32(data.count))
    args.uint32(0)
    args.opaque(data)
    return NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 7, args: args)
}

@Test func aClientThatLeavesInTheMiddleOfAWriteLeavesNothingBehind() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/f.bin", Data(repeating: 1, count: 100))
        let file = try await h.lookup("f.bin")
        let before = h.server.stats.connections
        // the record promises the whole WRITE and the client goes away after half of it
        for cut in [1, 3, 4, 7, 40, 200, 3000, 6000] {
            let client = try NFSTestClient(port: h.port)
            let whole = RecordAssembler.frame(writeCall(h, handle: file, offset: 0, Data(repeating: 9, count: 8192), xid: 0x77))
            try await client.sendRaw(Array(whole.prefix(cut)))
            client.close()
        }
        #expect(await h.eventually { h.server.stats.connections == before })
        #expect(h.server.stats.pendingWrites == 0)
        try await h.server.flushAll()
        #expect(await h.device.data("/f.bin") == Data(repeating: 1, count: 100))
        #expect(try await h.client.read(file, offset: 0, count: 100).data == Data(repeating: 1, count: 100))
    }
}

@Test func aClientThatLeavesWithoutReadingTheReplyOfAWriteStillHasItApplied() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/f.bin", Data(repeating: 1, count: 16))
        let file = try await h.lookup("f.bin")
        let client = try NFSTestClient(port: h.port)
        // a whole call, then gone before the reply: the server finishes the call and drops the reply
        try await client.sendRaw(RecordAssembler.frame(writeCall(h, handle: file, offset: 4, Data([7, 7, 7, 7]), xid: 0x78)))
        client.close()
        #expect(await h.eventually { (try? await h.client.read(file, offset: 0, count: 16).data) == Data([1, 1, 1, 1, 7, 7, 7, 7, 1, 1, 1, 1, 1, 1, 1, 1]) })
        #expect(await h.eventually { h.server.stats.connections == 1 })
        try await h.server.flushAll()
        #expect(await h.device.data("/f.bin") == Data([1, 1, 1, 1, 7, 7, 7, 7, 1, 1, 1, 1, 1, 1, 1, 1]))
    }
}

@Test func aCallSentInSeveralFragmentsIsAnsweredOnce() async throws {
    try await Harness.run { (h) async throws in
        var args = XDRWriter()
        args.fileHandle(h.root)
        let call = NFSTestClient.callBytes(xid: 0x99, program: 100003, version: 3, procedure: 1, args: args)
        // three fragments of the one record, the first two without the last-fragment bit, written a byte at a time at the seams
        func fragment(_ bytes: ArraySlice<UInt8>, last: Bool) -> [UInt8] {
            var out = XDRWriter()
            out.uint32(UInt32(bytes.count) | (last ? 0x8000_0000 : 0))
            return out.bytes + bytes
        }
        let a = fragment(call[0..<10], last: false)
        let b = fragment(call[10..<30], last: false)
        let c = fragment(call[30...], last: true)
        let all = a + b + c
        for byte in all { try await h.client.sendRaw([byte]) }
        let record = try #require(try await h.client.readRecord())
        let reply = try NFSTestClient.parseReply(record)
        #expect(reply.xid == 0x99)
        #expect(reply.kind == .success)
        var body = reply.body
        #expect(try body.uint32() == 0)
        // and the connection is in step afterwards
        #expect(try await h.client.getattr(h.root).0 == .ok)
    }
}

@Test func tooManyFragmentsOfOneRecordCloseTheConnection() async throws {
    try await Harness.run { (h) async throws in
        let other = try NFSTestClient(port: h.port)
        defer { other.close() }
        // 300 fragments of one byte that never end the record: the cap is 256
        var stream: [UInt8] = []
        for _ in 0..<300 { stream += [0, 0, 0, 1, 0] }
        try? await h.client.sendRaw(stream)
        #expect(try await h.client.readRecord() == nil)
        #expect(try await other.getattr(h.root).0 == .ok)
    }
}

/// The raw bytes of the next reply: the fragment headers and the sizes they announce.
private func readFragments(_ fd: Int32) -> [(last: Bool, length: Int)]? {
    var fragments: [(Bool, Int)] = []
    while true {
        var header = [UInt8](repeating: 0, count: 4)
        var done = 0
        while done < 4 {
            let n = header.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, 4 - done) }
            if n <= 0 { return nil }
            done += n
        }
        let word = UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3])
        let length = Int(word & 0x7fff_ffff)
        var body = [UInt8](repeating: 0, count: length)
        done = 0
        while done < length {
            let n = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, length - done) }
            if n <= 0 { return nil }
            done += n
        }
        fragments.append((word & 0x8000_0000 != 0, length))
        if word & 0x8000_0000 != 0 { return fragments.map { (last: $0.0, length: $0.1) } }
    }
}

@Test func everyReplyIsOneFragmentWithinTheLimitsTheServerAdvertises() async throws {
    let limit = 64 << 10
    try await Harness.run(options: Harness.tuned { $0.maxTransferSize = limit }) { (h) async throws in
        await h.device.put("/big.bin", pattern(300_000))
        for index in 0..<1500 { await h.device.put("/many/entry-number-\(index).txt", Data()) }
        let big = try await h.lookup("big.bin")
        let many = try await h.lookup("many")
        let fd = h.client.fd

        // a READ with the largest count a client can write, a READDIR and a READDIRPLUS the same way
        var read = XDRWriter()
        read.fileHandle(big)
        read.uint64(0)
        read.uint32(.max)
        var readdir = XDRWriter()
        readdir.fileHandle(many)
        readdir.uint64(0)
        readdir.uint64(0)
        readdir.uint32(.max)
        var plus = XDRWriter()
        plus.fileHandle(many)
        plus.uint64(0)
        plus.uint64(0)
        plus.uint32(.max)
        plus.uint32(.max)
        for (procedure, args) in [(6, read), (16, readdir), (17, plus)] as [(UInt32, XDRWriter)] {
            try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: 0x500 + procedure, program: 100003, version: 3, procedure: procedure, args: args)))
            let fragments = try #require(readFragments(fd), "procedure \(procedure)")
            #expect(fragments.count == 1, "procedure \(procedure): \(fragments)")
            #expect(fragments.allSatisfy { $0.length <= limit + 256 }, "procedure \(procedure): \(fragments)")
            #expect(fragments.last?.last == true)
        }
    }
}

@Test func aReplyIsNeverLargerThanTheCountOfAReaddirEvenWhenOneEntryDoesNotFit() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/d/\(String(repeating: "n", count: 200))", Data())
        let dir = try await h.lookup("d")
        // the entry for the long name needs more than this, "." and ".." do not: the page stops before it
        var args = XDRWriter()
        args.fileHandle(dir)
        args.uint64(0)
        args.uint64(0)
        args.uint32(200)
        let reply = try await h.client.call(procedure: 16, args: args)
        var body = reply.body
        #expect(try body.uint32() == 0)
        let record = 24 + body.remaining
        #expect(record - 24 <= 200)
        // the reply is not eof, and the next page (a count with room) has the long name
        let page = try await h.client.readdir(dir, plus: false, maxCount: 200)
        #expect(!page.eof)
        #expect(page.entries.map(\.name) == [".", ".."])
        let rest = try await h.client.readdir(dir, plus: false, cookie: page.entries.last!.cookie, verifier: page.verifier, maxCount: 4096)
        #expect(rest.entries.map(\.name) == [String(repeating: "n", count: 200)])
        #expect(rest.eof)
    }
}

/// A connection that ends with calls in flight (or replies not written yet) must give back what it held: libdispatch stops the
/// process when a semaphore is freed below its first value, which is what once happened here (a client that left before its replies).
@Test func clientsThatLeaveWithCallsInFlightNeverStopTheServer() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/f.txt", text: "x")
        let file = try await h.lookup("f.txt")
        var args = XDRWriter()
        args.fileHandle(file)
        for round in 0..<150 {
            let client = try NFSTestClient(port: h.port)
            var burst: [UInt8] = []
            for call in 0..<8 {
                burst += RecordAssembler.frame(NFSTestClient.callBytes(xid: UInt32(round * 10 + call), program: 100003, version: 3, procedure: 1, args: args))
            }
            try await client.sendRaw(burst)
            if round % 3 == 0 { _ = try await client.readRecord() }  // some leave after the first reply, the others at once
            client.close()
        }
        #expect(await h.eventually(10) { h.server.stats.connections == 1 })
        #expect(try await h.client.getattr(file).0 == .ok)
        // and the server can be stopped with a client in the middle of calls
        let last = try NFSTestClient(port: h.port)
        var burst: [UInt8] = []
        for call in 0..<8 { burst += RecordAssembler.frame(NFSTestClient.callBytes(xid: 5000 + UInt32(call), program: 100003, version: 3, procedure: 1, args: args)) }
        try await last.sendRaw(burst)
        await h.server.stop()
        last.close()
    }
}
