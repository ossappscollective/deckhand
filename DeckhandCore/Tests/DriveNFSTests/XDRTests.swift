import Foundation
import Testing
@testable import DriveNFS

// MARK: XDR

@Test func xdrRoundTripsEveryType() throws {
    var w = XDRWriter()
    w.uint32(0xdead_beef)
    w.int32(-7)
    w.uint64(0x0102_0304_0506_0708)
    w.bool(true)
    w.bool(false)
    w.string("héllo")
    w.opaque([1, 2, 3])
    w.fixedOpaque([9, 8, 7, 6, 5])
    var r = XDRReader(w.bytes)
    #expect(try r.uint32() == 0xdead_beef)
    #expect(try r.int32() == -7)
    #expect(try r.uint64() == 0x0102_0304_0506_0708)
    #expect(try r.bool() == true)
    #expect(try r.bool() == false)
    #expect(try r.string(maxLength: 100) == "héllo")
    #expect(try r.opaque(maxLength: 3) == [1, 2, 3])
    #expect(try r.fixedOpaque(5) == [9, 8, 7, 6, 5])
    #expect(r.remaining == 0)
}

@Test func xdrPadsToFourBytes() {
    for count in 0...9 {
        var w = XDRWriter()
        w.opaque([UInt8](repeating: 0xaa, count: count))
        #expect(w.bytes.count == 4 + (count + 3) / 4 * 4)
    }
}

@Test func xdrRejectsShortAndHostileInput() {
    var r = XDRReader([0, 0, 1])
    #expect(throws: XDRError.truncated) { try r.uint32() }
    var big = XDRReader([0xff, 0xff, 0xff, 0xff, 1, 2, 3, 4])
    #expect(throws: XDRError.tooLong) { try big.opaque(maxLength: 1024) }
    // a length that fits the limit but not the message
    var lying = XDRReader([0, 0, 0, 100, 1, 2, 3, 4])
    #expect(throws: XDRError.truncated) { try lying.opaque(maxLength: 1024) }
    var notBool = XDRReader([0, 0, 0, 2])
    #expect(throws: XDRError.invalid) { try notBool.bool() }
    var badUTF8 = XDRReader([0, 0, 0, 2, 0xff, 0xfe, 0, 0])
    #expect(throws: XDRError.invalid) { try badUTF8.string(maxLength: 10) }
    var neg = XDRReader([1, 2, 3, 4])
    #expect(throws: XDRError.invalid) { try neg.fixedOpaque(-1) }
}

@Test func xdrReaderNeverTrapsOnRandomBytes() {
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<2000 {
        let length = Int.random(in: 0...64, using: &generator)
        let bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
        var r = XDRReader(bytes)
        for _ in 0..<10 {
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: _ = try? r.uint32()
            case 1: _ = try? r.uint64()
            case 2: _ = try? r.opaque(maxLength: 32)
            case 3: _ = try? r.string(maxLength: 32)
            case 4: _ = try? r.bool()
            default: _ = try? r.fixedOpaque(Int.random(in: -2...40, using: &generator))
            }
        }
    }
}

// MARK: RPC

@Test func rpcParsesACallWithAuthSys() throws {
    var args = XDRWriter()
    args.uint32(42)
    let record = NFSTestClient.callBytes(xid: 7, program: 100003, version: 3, procedure: 1, args: args)
    guard case .call(var call) = RPCParser.parse(record) else { Issue.record("not a call"); return }
    #expect(call.xid == 7)
    #expect(call.program == 100003)
    #expect(call.version == 3)
    #expect(call.procedure == 1)
    #expect(call.credential.flavor == 1)
    #expect(call.credential.uid == 501)
    #expect(call.credential.machine == "test-client")
    #expect(try call.arguments.uint32() == 42)
}

@Test func rpcAcceptsAuthNone() {
    let record = NFSTestClient.callBytes(xid: 1, program: 100003, version: 3, procedure: 0, authSys: false)
    guard case .call(let call) = RPCParser.parse(record) else { Issue.record("not a call"); return }
    #expect(call.credential.flavor == 0)
}

@Test func rpcAnswersAWrongRpcVersionWithAMismatch() throws {
    let record = NFSTestClient.callBytes(xid: 9, program: 100003, version: 3, procedure: 0, rpcVersion: 3)
    guard case .reply(let bytes) = RPCParser.parse(record) else { Issue.record("no reply"); return }
    let reply = try NFSTestClient.parseReply(bytes)
    #expect(reply.xid == 9)
    #expect(reply.kind == .rpcMismatch(2, 2))
}

@Test func rpcRejectsUnknownAndBrokenCredentials() throws {
    var out = XDRWriter()
    out.uint32(5)  // xid
    out.uint32(0)
    out.uint32(2)
    out.uint32(100003)
    out.uint32(3)
    out.uint32(0)
    out.uint32(6)  // RPCSEC_GSS
    out.opaque([1, 2, 3, 4])
    out.uint32(0)
    out.uint32(0)
    guard case .reply(let bytes) = RPCParser.parse(out.bytes) else { Issue.record("no reply"); return }
    #expect(try NFSTestClient.parseReply(bytes).kind == .authError(5))

    var broken = XDRWriter()
    broken.uint32(6)
    broken.uint32(0)
    broken.uint32(2)
    broken.uint32(100003)
    broken.uint32(3)
    broken.uint32(0)
    broken.uint32(1)  // AUTH_SYS with a body that is not one
    broken.opaque([0, 0, 0, 1, 0xff])
    broken.uint32(0)
    broken.uint32(0)
    guard case .reply(let bytes2) = RPCParser.parse(broken.bytes) else { Issue.record("no reply"); return }
    #expect(try NFSTestClient.parseReply(bytes2).kind == .authError(1))
}

@Test func rpcTruncatedAndGarbageMessagesNeverTrap() throws {
    let good = NFSTestClient.callBytes(xid: 3, program: 100003, version: 3, procedure: 6)
    for cut in 0..<good.count {
        switch RPCParser.parse(Array(good.prefix(cut))) {
        case .drop, .reply, .call: break
        }
    }
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<2000 {
        let bytes = (0..<Int.random(in: 0...80, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        _ = RPCParser.parse(bytes)
    }
    // a reply sent to us, and a message too short to name an xid, are dropped
    if case .drop = RPCParser.parse([0, 0, 0, 1]) {} else { Issue.record("expected drop") }
    var reply = XDRWriter()
    reply.uint32(1)
    reply.uint32(1)
    if case .drop = RPCParser.parse(reply.bytes) {} else { Issue.record("expected drop") }
}

// MARK: Record marking

@Test func recordsJoinFragmentsAndSplitStreams() throws {
    var assembler = RecordAssembler(maxRecordSize: 1024)
    // one record in two fragments, then a second record, delivered a byte at a time
    var stream: [UInt8] = []
    stream += [0, 0, 0, 3, 1, 2, 3]
    stream += [0x80, 0, 0, 2, 4, 5]
    stream += RecordAssembler.frame([9, 9])
    var records: [[UInt8]] = []
    for byte in stream { records += try assembler.append([byte]) }
    #expect(records == [[1, 2, 3, 4, 5], [9, 9]])
    #expect(assembler.bufferedBytes == 0)
}

@Test func recordsHandleManyRecordsInOneChunk() throws {
    var assembler = RecordAssembler(maxRecordSize: 1024)
    var stream: [UInt8] = []
    for n in 0..<100 { stream += RecordAssembler.frame([UInt8(n)]) }
    let records = try assembler.append(stream)
    #expect(records.count == 100)
    #expect(records[99] == [99])
}

@Test func recordsRefuseOversizedAndEndlessFragments() throws {
    var assembler = RecordAssembler(maxRecordSize: 100)
    // the header alone is enough to refuse: no memory is reserved for a claimed 2 GiB
    #expect(throws: RecordAssembler.Failure.oversized) { try assembler.append([0xff, 0xff, 0xff, 0xff]) }
    var split = RecordAssembler(maxRecordSize: 100)
    _ = try split.append([0, 0, 0, 60] + [UInt8](repeating: 1, count: 60))
    #expect(throws: RecordAssembler.Failure.oversized) { try split.append([0, 0, 0, 60]) }
    var spinning = RecordAssembler(maxRecordSize: 100, maxFragments: 16)
    var failure: RecordAssembler.Failure?
    do {
        for _ in 0..<100 { _ = try spinning.append([0, 0, 0, 0]) }
    } catch let error as RecordAssembler.Failure {
        failure = error
    }
    #expect(failure == .tooManyFragments)
}

@Test func recordAssemblerSurvivesRandomStreams() {
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<500 {
        var assembler = RecordAssembler(maxRecordSize: 4096, maxFragments: 32)
        for _ in 0..<20 {
            let bytes = (0..<Int.random(in: 0...64, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            do { _ = try assembler.append(bytes) } catch { break }
        }
        #expect(assembler.bufferedBytes <= 4096 + 64)
    }
}

// MARK: Intervals

@Test func intervalSetMergesAndFindsGaps() {
    var set = IntervalSet()
    set.insert(10..<20)
    set.insert(30..<40)
    set.insert(15..<32)
    #expect(set.ranges == [10..<40])
    set.insert(50..<60)
    set.insert(0..<5)
    #expect(set.ranges == [0..<5, 10..<40, 50..<60])
    #expect(set.gaps(in: 0..<70) == [5..<10, 40..<50, 60..<70])
    #expect(set.gaps(in: 12..<35).isEmpty)
    #expect(set.gaps(in: 3..<12) == [5..<10])
    set.clip(to: 45)
    #expect(set.ranges == [0..<5, 10..<40])
    set.insert(5..<10)
    #expect(set.ranges == [0..<40])
    set.insert(7..<7)
    #expect(set.ranges == [0..<40])
}

// MARK: Names

@Test func macJunkIsRecognised() {
    for name in [".DS_Store", "._photo.jpg", ".Spotlight-V100", ".Trashes", ".fseventsd", ".metadata_never_index", ".localized", ".nfs.00001234.0004"] {
        #expect(MacJunk.isJunk(name), "\(name)")
    }
    for name in ["photo.jpg", ".hiddenfile", "DS_Store", "._", "a._b", ".nfs", "DCIM"] {
        #expect(name == "._" ? MacJunk.isJunk(name) : !MacJunk.isJunk(name), "\(name)")
    }
}
