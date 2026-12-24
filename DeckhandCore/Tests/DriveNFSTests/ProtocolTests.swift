import DriveKit
import Foundation
import Testing
@testable import DriveNFS

// MARK: MOUNT

@Test func mountReturnsTheRootHandleAndFlavors() async throws {
    try await Harness.run { (h) async throws in
        let mounted = try await h.client.mount()
        #expect(mounted.status == 0)
        #expect(mounted.handle.count == NFSLimits.handleSize)
        #expect(mounted.handle == h.root)
        #expect(mounted.flavors == [1, 0])
        // a second mount of the same export gives the same handle
        #expect(try await h.client.mount(path: "//" + String(h.server.mountPath.dropFirst()) + "/").handle == h.root)
        let attr = try await h.client.getattr(mounted.handle)
        #expect(attr.0 == .ok)
        #expect(attr.1?.type == 2)
    }
}

@Test func mountRefusesAnyOtherExport() async throws {
    try await Harness.run { (h) async throws in
        #expect(try await h.client.mount(path: "/sdcard").status == 2)
        // the root is not the export: only the path of this mount is
        #expect(try await h.client.mount(path: "/").status == 2)
        #expect(try await h.client.mount(path: "//").status == 2)
        #expect(try await h.client.mount(path: String(h.server.mountPath.dropFirst())).status == 2)
        #expect(try await h.client.mount(path: h.server.mountPath + "/x").status == 2)
        let lastDigit = h.server.mountPath.last == "0" ? "1" : "0"
        #expect(try await h.client.mount(path: String(h.server.mountPath.dropLast()) + lastDigit).status == 2)
        #expect(try await h.client.mount(path: String(h.server.mountPath.dropLast())).status == 2)
        #expect(try await h.client.mount(path: "").status == 2)
        #expect(try await h.client.mount(path: "/../..").status == 2)
        #expect(try await h.client.mount(path: String(repeating: "a", count: 2000)).status == 63)
    }
}

@Test func mountNeedsTheRootToBeAFolderOnTheDevice() async throws {
    let device = FakeDevice()
    await device.put("/file.txt", text: "x")
    for (root, expected) in [("/missing", UInt32(2)), ("/file.txt", UInt32(20))] {
        let server = NFSServer(export: NFSExport(fileSystem: device, rootPath: root))
        let client = try NFSTestClient(port: try await server.start())
        #expect(try await client.mount().status == expected)
        client.close()
        await server.stop()
    }
}

@Test func mountDumpListsAndUnmountForgets() async throws {
    try await Harness.run { (h) async throws in
        var r = try await h.client.call(program: 100005, procedure: 2).body
        #expect(try r.bool() == true)
        #expect(try r.string(maxLength: 255) == "127.0.0.1")
        #expect(try r.string(maxLength: 255) == "/")
        #expect(try r.bool() == false)
        var path = XDRWriter()
        path.string("/")
        try await h.client.call(program: 100005, procedure: 3, args: path)
        var after = try await h.client.call(program: 100005, procedure: 2).body
        #expect(try after.bool() == false)
        _ = try await h.client.mount()
        try await h.client.call(program: 100005, procedure: 4)
        var gone = try await h.client.call(program: 100005, procedure: 2).body
        #expect(try gone.bool() == false)
    }
}

@Test func mountExportListsNothingWhileTheMountPathIsASecret() async throws {
    try await Harness.run { (h) async throws in
        var r = try await h.client.call(program: 100005, procedure: 5).body
        #expect(try r.bool() == false)
    }
}

@Test func mountExportListsTheRootOfAnOpenExport() async throws {
    // a validation harness binds to an address of its own and mounts "/" from another machine
    let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/"), testOnlyBindAddress: "127.0.0.1")
    #expect(server.mountPath == "/")
    let client = try NFSTestClient(port: try await server.start())
    var r = try await client.call(program: 100005, procedure: 5).body
    #expect(try r.bool() == true)
    #expect(try r.string(maxLength: 255) == "/")
    #expect(try r.bool() == false)
    #expect(try r.bool() == false)
    #expect(try await client.mount().status == 0)
    client.close()
    await server.stop()
}

// MARK: RPC errors over the wire

@Test func unknownProgramsVersionsAndProceduresGetTheRightErrors() async throws {
    try await Harness.run { (h) async throws in
        #expect(try await h.client.call(program: 100000, version: 2, procedure: 0).kind == .progUnavail)
        #expect(try await h.client.call(program: 100003, version: 4, procedure: 0).kind == .progMismatch(3, 3))
        #expect(try await h.client.call(program: 100003, version: 2, procedure: 0).kind == .progMismatch(3, 3))
        #expect(try await h.client.call(program: 100005, version: 1, procedure: 0).kind == .progMismatch(3, 3))
        #expect(try await h.client.call(program: 100003, version: 3, procedure: 22).kind == .procUnavail)
        #expect(try await h.client.call(program: 100005, version: 3, procedure: 6).kind == .procUnavail)
        #expect(try await h.client.call(program: 100003, version: 3, procedure: 0).kind == .success)
        // arguments that do not decode
        #expect(try await h.client.call(procedure: NFSProgram.Procedure.getattr.rawValue).kind == .garbageArgs)
        var truncated = XDRWriter()
        truncated.uint32(24)
        truncated.fixedOpaque([1, 2, 3])
        #expect(try await h.client.call(procedure: NFSProgram.Procedure.lookup.rawValue, args: truncated).kind == .garbageArgs)
    }
}

@Test func aWrongRpcVersionAndAuthFlavorsAreAnsweredOverTheWire() async throws {
    try await Harness.run { (h) async throws in
        let xid = h.client.freshXid()
        try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 0, rpcVersion: 1)))
        let reply = try NFSTestClient.parseReply(try #require(try await h.client.readRecord()))
        #expect(reply.xid == xid)
        #expect(reply.kind == .rpcMismatch(2, 2))
        // AUTH_NONE is fine
        #expect(try await h.client.call(procedure: 0, authSys: false).kind == .success)
    }
}

@Test func garbageRecordsNeverHurtTheServer() async throws {
    try await Harness.run { (h) async throws in
        // too short to hold an xid: dropped, the connection stays
        try await h.client.sendRaw(RecordAssembler.frame([1, 2]))
        // a reply instead of a call: dropped
        var reply = XDRWriter()
        reply.uint32(77)
        reply.uint32(1)
        reply.uint32(0)
        try await h.client.sendRaw(RecordAssembler.frame(reply.bytes))
        // random bytes behind a good header
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let junk = (0..<Int.random(in: 4...120, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            try await h.client.sendRaw(RecordAssembler.frame(junk))
        }
        // the connection still works: its answers to the junk come first, and then the real one
        let xid = h.client.freshXid()
        try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 0)))
        var found = false
        for _ in 0..<60 {
            guard let record = try await h.client.readRecord() else { break }
            if (try? NFSTestClient.parseReply(record))?.xid == xid {
                found = true
                break
            }
        }
        #expect(found)
        #expect(try await h.client.getattr(h.root).0 == .ok)
    }
}

@Test func anOversizedRecordClosesOnlyThatConnection() async throws {
    try await Harness.run { (h) async throws in
        let other = try NFSTestClient(port: h.port)
        defer { other.close() }
        // a header that claims 1 GiB: the server hangs up without reading it
        try await h.client.sendRaw([0xbf, 0xff, 0xff, 0xff])
        #expect(try await h.client.readRecord() == nil)
        #expect(try await other.getattr(h.root).0 == .ok)
        #expect(h.server.stats.errors >= 1)
    }
}

@Test func truncatedRecordsThenADisconnectLeaveNothingBehind() async throws {
    try await Harness.run { (h) async throws in
        for _ in 0..<20 {
            let c = try NFSTestClient(port: h.port)
            try await c.sendRaw([0x80, 0, 0, 0x40, 1, 2, 3])  // promises 64 bytes, sends 3
            c.close()
        }
        let ok = await h.eventually { h.server.stats.connections == 1 }
        #expect(ok)
        #expect(try await h.client.getattr(h.root).0 == .ok)
    }
}

@Test func manyPipelinedCallsAreAnsweredByXid() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/a.txt", text: "hello")
        await h.device.delay("read", .milliseconds(5))
        let file = try await h.lookup("a.txt")
        var sent: [UInt32] = []
        for index in 0..<200 {
            let xid = h.client.freshXid()
            sent.append(xid)
            var args = XDRWriter()
            args.fileHandle(file)
            if index % 2 == 0 {
                args.uint64(0)
                args.uint32(5)
                try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 6, args: args)))
            } else {
                try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: xid, program: 100003, version: 3, procedure: 1, args: args)))
            }
        }
        var seen = Set<UInt32>()
        for _ in 0..<200 {
            let record = try #require(try await h.client.readRecord())
            let reply = try NFSTestClient.parseReply(record)
            #expect(reply.kind == .success)
            seen.insert(reply.xid)
        }
        #expect(seen == Set(sent))
        #expect(h.server.stats.requests >= 200)
    }
}

@Test func slowCallsDoNotBlockFastOnes() async throws {
    try await Harness.run { (h) async throws in
        await h.device.put("/slow.bin", Data(repeating: 1, count: 1000))
        let slow = try await h.lookup("slow.bin")
        await h.device.delay("read", .seconds(1))
        let started = ContinuousClock.now
        var slowArgs = XDRWriter()
        slowArgs.fileHandle(slow)
        slowArgs.uint64(0)
        slowArgs.uint32(100)
        let slowXid = h.client.freshXid()
        try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: slowXid, program: 100003, version: 3, procedure: 6, args: slowArgs)))
        let fastXid = h.client.freshXid()
        var fastArgs = XDRWriter()
        fastArgs.fileHandle(h.root)
        try await h.client.sendRaw(RecordAssembler.frame(NFSTestClient.callBytes(xid: fastXid, program: 100003, version: 3, procedure: 1, args: fastArgs)))
        let first = try NFSTestClient.parseReply(try #require(try await h.client.readRecord()))
        #expect(first.xid == fastXid)
        #expect(ContinuousClock.now - started < .milliseconds(800))
        let second = try NFSTestClient.parseReply(try #require(try await h.client.readRecord()))
        #expect(second.xid == slowXid)
    }
}

@Test func theServerListensOnLoopbackOnly() async throws {
    try await Harness.run { (h) async throws in
        #expect(h.port != 0)
        #expect(h.port != 2049)
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-a", "-p", "\(getpid())", "-iTCP:\(h.port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        try lsof.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        lsof.waitUntilExit()
        #expect(output.contains("127.0.0.1:\(h.port)"), "\(output)")
        #expect(!output.contains("*:\(h.port)"))
    }
}

@Test func stopClosesEverythingAndTheServerCanStartAgain() async throws {
    let device = FakeDevice()
    let export = NFSExport(fileSystem: device, rootPath: "/")
    let server = NFSServer(export: export)
    let first = try await server.start()
    let client = try NFSTestClient(port: first)
    let handle = try await client.mount().handle
    #expect(try await client.getattr(handle).0 == .ok)
    let oldVerifier = try await client.commit(handle).1
    await server.stop()
    #expect(try await client.readRecord() == nil)
    #expect(throws: (any Error).self) { _ = try NFSTestClient(port: first) }
    client.close()
    let second = try await server.start()
    let again = try NFSTestClient(port: second)
    #expect(try await again.getattr(handle).0 == .ok)
    // a restarted server has a new write verifier: clients resend what they had not committed
    #expect(try await again.commit(handle).1 != oldVerifier)
    again.close()
    await server.stop()
    await server.stop()
}

@Test func tooManyConnectionsAreRefusedNotQueued() async throws {
    let device = FakeDevice()
    let export = NFSExport(fileSystem: device, rootPath: "/")
    let server = NFSServer(export: export, maxConnections: 3)
    let port = try await server.start()
    var clients: [NFSTestClient] = []
    for _ in 0..<3 { clients.append(try NFSTestClient(port: port)) }
    for client in clients { _ = try await client.mount() }
    let extra = try NFSTestClient(port: port)
    #expect(try await extra.readRecord() == nil)
    extra.close()
    for client in clients { client.close() }
    await server.stop()
}
