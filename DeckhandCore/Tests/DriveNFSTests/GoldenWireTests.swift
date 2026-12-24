import DriveKit
import Foundation
import Testing
@testable import DriveNFS

// The bytes of every reply, written out by hand from RFC 1813 (NFS v3 and MOUNT v3), RFC 5531 (ONC RPC) and RFC 4506 (XDR), and
// compared to what the server sends over a socket. The other tests decode replies with the server's own XDR types, which would
// agree with a field in the wrong place; these do not.
//
// A reply is written as hex words (any run of hex digits; `//` starts a comment). `{name}` stands for bytes the test knows only at run
// time (a file handle, the random volume id) and `{any:N}` for N bytes that depend on the clock (the times of an item made just now).

private enum Golden {
    enum Piece {
        case bytes([UInt8])
        case any(Int)
    }

    static func pieces(_ template: String, _ names: [String: [UInt8]]) -> [Piece] {
        var out: [Piece] = []
        for line in template.split(separator: "\n", omittingEmptySubsequences: true) {
            let code = line.components(separatedBy: "//")[0]
            for token in code.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
                if token.hasPrefix("{"), token.hasSuffix("}") {
                    let inner = String(token.dropFirst().dropLast())
                    if inner.hasPrefix("any:"), let count = Int(inner.dropFirst(4)) {
                        out.append(.any(count))
                    } else if let bytes = names[inner] {
                        out.append(.bytes(bytes))
                    } else {
                        Issue.record("the template names {\(inner)}, which the test did not give")
                    }
                } else {
                    var bytes: [UInt8] = []
                    var index = token.startIndex
                    while index < token.endIndex {
                        let next = token.index(index, offsetBy: 2, limitedBy: token.endIndex) ?? token.endIndex
                        if let byte = UInt8(token[index..<next], radix: 16), token.distance(from: index, to: next) == 2 {
                            bytes.append(byte)
                        } else {
                            Issue.record("bad hex in the template: \(token)")
                        }
                        index = next
                    }
                    out.append(.bytes(bytes))
                }
            }
        }
        return out
    }

    static func words(_ bytes: [UInt8]) -> String {
        stride(from: 0, to: bytes.count, by: 4).map { start in
            bytes[start..<min(start + 4, bytes.count)].map { String(format: "%02X", $0) }.joined()
        }.joined(separator: " ")
    }

    /// Records an issue that shows where the two differ when `actual` is not what `template` describes.
    static func check(_ actual: [UInt8], _ template: String, _ names: [String: [UInt8]], at location: SourceLocation) {
        var expected: [UInt8] = []
        var wildcard: [Bool] = []
        for piece in pieces(template, names) {
            switch piece {
            case .bytes(let bytes):
                expected.append(contentsOf: bytes)
                wildcard.append(contentsOf: repeatElement(false, count: bytes.count))
            case .any(let count):
                expected.append(contentsOf: repeatElement(0, count: count))
                wildcard.append(contentsOf: repeatElement(true, count: count))
            }
        }
        var difference: Int?
        for index in 0..<min(expected.count, actual.count) where !wildcard[index] && expected[index] != actual[index] {
            difference = index
            break
        }
        if difference == nil, expected.count != actual.count { difference = min(expected.count, actual.count) }
        guard let at = difference else { return }
        let word = at / 4
        let shown = wildcard.enumerated().map { wildcard[$0.offset] ? UInt8(0) : expected[$0.offset] }
        Issue.record(
            """
            reply differs at byte \(at) (word \(word)); expected \(expected.count) bytes, got \(actual.count)
            expected: \(words(shown))
            actual:   \(words(actual))
            """,
            sourceLocation: location)
    }

    static func be(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * $0)) }
    }

    static func be(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * $0)) }
    }
}

// MARK: Fragments of templates

private func word(_ value: UInt32) -> String { String(format: "%08X", value) }
private func pair(_ value: UInt64) -> String { word(UInt32(value >> 32)) + " " + word(UInt32(truncatingIfNeeded: value)) }

/// The times of items that came from the fake device (2023-11-14 22:13:20 UTC) as atime, mtime and ctime.
private let deviceTimes = "6553F100 00000000  6553F100 00000000  6553F100 00000000"
private let nowTimes = "{any:24}"

/// A fattr3: 84 bytes, field by field.
private func fattr(
    type: UInt32, mode: UInt32, nlink: UInt32 = 1, size: UInt64, used: UInt64? = nil, fileid: UInt64, times: String = deviceTimes
) -> String {
    """
    \(word(type))  // type
    \(word(mode))  // mode
    \(word(nlink))  // nlink
    000001F5  // uid 501
    00000014  // gid 20
    \(pair(size))  // size
    \(pair(used ?? (type == 2 ? 4096 : (size + 4095) / 4096 * 4096)))  // used
    00000000 00000000  // rdev
    {fsid}  // fsid
    \(pair(fileid))  // fileid
    \(times)  // atime, mtime, ctime
    """
}

private let rootAttr = fattr(type: 2, mode: 0o755, nlink: 2, size: 4096, fileid: 2)

/// pre_op_attr of the root as the device made it: present, size 4096 and its times.
private let rootPre = """
    00000001
    00000000 00001000  // size
    6553F100 00000000  // mtime
    6553F100 00000000  // ctime
    """

/// wcc_data of a folder that did not change: its attributes before and after.
private let rootWccUnchanged = """
    \(rootPre)
    00000001
    \(rootAttr)
    """

/// wcc_data of the root after something changed in it: the same before, a new modification time after.
private let rootWccChanged = """
    \(rootPre)
    00000001
    \(fattr(type: 2, mode: 0o755, nlink: 2, size: 4096, fileid: 2, times: nowTimes))
    """

/// wcc_data of the root once something in it changed earlier: both its times are the time of that change.
private let rootWccTouched = """
    00000001
    00000000 00001000  // size
    {any:16}  // mtime, ctime
    00000001
    \(fattr(type: 2, mode: 0o755, nlink: 2, size: 4096, fileid: 2, times: nowTimes))
    """

private func filePre(size: UInt64) -> String {
    """
    00000001
    \(pair(size))  // size
    6553F100 00000000  // mtime
    6553F100 00000000  // ctime
    """
}

private func handle(_ name: String) -> String {
    """
    00000018  // a handle is 24 bytes
    {\(name)}
    """
}

private func padded(_ text: String) -> String {
    let bytes = Array(text.utf8)
    let body = bytes.map { String(format: "%02X", $0) }.joined() + String(repeating: "00", count: (4 - bytes.count % 4) % 4)
    return "\(word(UInt32(bytes.count)))  // \(text)\n\(body)"
}

// MARK: Driver

/// Sends calls with xids of its own and checks the whole record that comes back.
private final class Wire {
    let h: Harness
    private var xid: UInt32 = 0x00C0_FF00
    private var names: [String: [UInt8]] = [:]
    private(set) var instanceHigh: UInt64 = 0

    init(_ h: Harness) async {
        self.h = h
        names["root"] = h.root
        names["fsid"] = Golden.be(await h.export.fsid)
        names["verf"] = Golden.be(await h.export.writeVerifier)
        // the verifier of a directory scan is the instance's upper half and the number of the scan, 1 for the first
        let instance = await h.export.instance
        instanceHigh = (instance >> 32) << 32
        names["snap"] = Golden.be(instanceHigh | 1)
        names["snap2"] = Golden.be(instanceHigh | 2)
    }

    func name(_ key: String, _ value: [UInt8]) { names[key] = value }

    func send(program: UInt32 = 100003, version: UInt32 = 3, procedure: UInt32, _ args: XDRWriter = XDRWriter(), rpcVersion: UInt32 = 2) async throws -> (xid: UInt32, record: [UInt8]) {
        xid += 1
        let bytes = NFSTestClient.callBytes(xid: xid, program: program, version: version, procedure: procedure, args: args, rpcVersion: rpcVersion)
        return (xid, try await roundTrip(bytes))
    }

    func roundTrip(_ call: [UInt8]) async throws -> [UInt8] {
        try await h.client.sendRaw(RecordAssembler.frame(call))
        guard let record = try await h.client.readRecord() else { throw NFSTestClient.Failure(description: "connection closed") }
        return record
    }

    static let accepted = "{xid} 00000001 00000000 00000000 00000000 00000000"  // xid, REPLY, MSG_ACCEPTED, AUTH_NONE verifier, SUCCESS

    /// Checks a reply to the call with `xid`: the RPC header and `body`.
    func verify(_ record: [UInt8], xid: UInt32, _ body: String, line: SourceLocation) {
        var all = names
        all["xid"] = Golden.be(xid)
        Golden.check(record, Self.accepted + "\n" + body, all, at: line)
    }

    /// An NFS procedure whose reply is the RPC header and `body`.
    func nfs(
        _ procedure: NFSProgram.Procedure, _ args: XDRWriter = XDRWriter(), _ body: String, line: SourceLocation = #_sourceLocation
    ) async throws {
        let (xid, record) = try await send(procedure: procedure.rawValue, args)
        verify(record, xid: xid, body, line: line)
    }

    /// The handle a CREATE or MKDIR reply carries (after the RPC header, the status and the "handle follows" flag).
    static func handleInReply(_ record: [UInt8]) throws -> [UInt8] {
        var reader = XDRReader(record)
        for _ in 0..<7 { _ = try reader.uint32() }
        guard try reader.uint32() == 1 else { throw NFSTestClient.Failure(description: "no handle in the reply") }
        return try reader.opaque(maxLength: 64)
    }

    func mount(_ procedure: UInt32, _ args: XDRWriter = XDRWriter(), _ body: String, line: SourceLocation = #_sourceLocation) async throws {
        let (xid, record) = try await send(program: 100005, procedure: procedure, args)
        verify(record, xid: xid, body, line: line)
    }

    /// A reply that is not an accepted success: the whole text of it.
    func raw(_ call: (UInt32) -> [UInt8], _ template: String, line: SourceLocation = #_sourceLocation) async throws {
        xid += 1
        let record = try await roundTrip(call(xid))
        var all = names
        all["xid"] = Golden.be(xid)
        Golden.check(record, template, all, at: line)
    }
}

private let options = Harness.tuned {
    $0.ownerUID = 501
    $0.ownerGID = 20
    $0.exposeNeverIndex = false
}

private func args(_ build: (inout XDRWriter) -> Void) -> XDRWriter {
    var out = XDRWriter()
    build(&out)
    return out
}

// MARK: RPC level (RFC 5531)

@Test func theRpcRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        let w = await Wire(h)
        // NULL: the header and nothing else
        let (xid, record) = try await w.send(procedure: 0)
        #expect(record == Golden.be(xid) + Golden.be(UInt32(1)) + [UInt8](repeating: 0, count: 16))
        // a version the server does not speak: PROG_MISMATCH with the range it does (3 to 3)
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100003, version: 2, procedure: 0) }, "{xid} 00000001 00000000 00000000 00000000 00000002 00000003 00000003")
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100005, version: 1, procedure: 0) }, "{xid} 00000001 00000000 00000000 00000000 00000002 00000003 00000003")
        // a procedure that does not exist (NFS has 0 to 21, MOUNT 0 to 5)
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100003, version: 3, procedure: 22) }, "{xid} 00000001 00000000 00000000 00000000 00000003")
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100005, version: 3, procedure: 6) }, "{xid} 00000001 00000000 00000000 00000000 00000003")
        // a program that is not served
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100004, version: 3, procedure: 0) }, "{xid} 00000001 00000000 00000000 00000000 00000001")
        // RPC version 3: MSG_DENIED, RPC_MISMATCH, the only version is 2
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100003, version: 3, procedure: 0, rpcVersion: 3) }, "{xid} 00000001 00000001 00000000 00000002 00000002")
        // arguments that do not decode: GARBAGE_ARGS
        try await w.raw({ NFSTestClient.callBytes(xid: $0, program: 100003, version: 3, procedure: 1) }, "{xid} 00000001 00000000 00000000 00000000 00000004")
        // an unknown credential flavor: MSG_DENIED, AUTH_ERROR, AUTH_TOOWEAK
        try await w.raw({
            var out = XDRWriter()
            out.uint32($0)
            out.uint32(0)
            out.uint32(2)
            out.uint32(100003)
            out.uint32(3)
            out.uint32(0)
            out.uint32(99)  // flavor
            out.uint32(0)
            out.uint32(0)
            out.uint32(0)
            return out.bytes
        }, "{xid} 00000001 00000001 00000001 00000005")
        // an AUTH_SYS credential that is cut short: AUTH_BADCRED
        try await w.raw({
            var out = XDRWriter()
            out.uint32($0)
            out.uint32(0)
            out.uint32(2)
            out.uint32(100003)
            out.uint32(3)
            out.uint32(0)
            out.uint32(1)
            out.opaque([0, 0, 0, 1])
            out.uint32(0)
            out.uint32(0)
            return out.bytes
        }, "{xid} 00000001 00000001 00000001 00000001")
    }
}

// MARK: MOUNT v3 (RFC 1813 appendix I)

@Test func theMountRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        let w = await Wire(h)
        try await w.mount(0, XDRWriter(), "")  // NULL
        // MNT: MNT3_OK, the handle, the two flavors (AUTH_SYS, AUTH_NONE)
        try await w.mount(1, args { $0.string(h.server.mountPath) }, """
            00000000
            \(handle("root"))
            00000002  // two flavors
            00000001  // AUTH_SYS
            00000000  // AUTH_NONE
            """)
        // MNT of a path that is not exported (and of "/": the path of the mount is a secret): MNT3ERR_NOENT, status only
        try await w.mount(1, args { $0.string("/elsewhere") }, "00000002")
        try await w.mount(1, args { $0.string("/") }, "00000002")
        // MNT of a path of 1024 bytes and more: MNT3ERR_NAMETOOLONG
        try await w.mount(1, args { $0.string(String(repeating: "x", count: 1025)) }, "0000003F")
        // DUMP: one entry (the client of this test, loopback, with the path), then no more
        try await w.mount(2, XDRWriter(), """
            00000001  // an entry follows
            \(padded("127.0.0.1"))
            \(padded("/"))
            00000000  // no more
            """)
        // EXPORT: nothing (the name of the export is the secret of the mount)
        try await w.mount(5, XDRWriter(), "00000000")
        // UMNT and UMNTALL answer with nothing; DUMP is then empty
        try await w.mount(3, args { $0.string("/") }, "")
        try await w.mount(2, XDRWriter(), "00000000")
        try await w.mount(4, XDRWriter(), "")
    }
}

// MARK: NFS v3 attributes and lookups

@Test func getattrAccessAndLookupRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/hello.txt", text: "hello")
        await h.device.put("/script.sh", text: "#!", permissions: 0o755)
        await h.device.putDirectory("/dir")
        let hello = try await h.lookup("hello.txt")  // file id 3
        let script = try await h.lookup("script.sh")  // 4
        let w = await Wire(h)
        w.name("hello", hello)
        w.name("script", script)

        // GETATTR of the root: every field of the 84 bytes
        try await w.nfs(.getattr, args { $0.fileHandle(h.root) }, """
            00000000  // NFS3_OK
            00000002  // type NF3DIR
            000001ED  // mode 0755
            00000002  // nlink
            000001F5  // uid
            00000014  // gid
            00000000 00001000  // size
            00000000 00001000  // used
            00000000 00000000  // rdev (specdata3)
            {fsid}
            00000000 00000002  // fileid
            6553F100 00000000  // atime
            6553F100 00000000  // mtime
            6553F100 00000000  // ctime
            """)
        // GETATTR of a file: the owner can always read and write, whatever the device says
        try await w.nfs(.getattr, args { $0.fileHandle(hello) }, """
            00000000
            \(fattr(type: 1, mode: 0o644, size: 5, fileid: 3))
            """)
        // errors of GETATTR carry nothing after the status
        try await w.nfs(.getattr, args { $0.fileHandle([1, 2, 3]) }, "00002711")  // NFS3ERR_BADHANDLE
        try await w.nfs(.getattr, args { $0.fileHandle([UInt8](repeating: 0, count: 24)) }, "00002711")

        // LOOKUP: the handle, the attributes of the object, the attributes of the folder
        try await w.nfs(.lookup, args { $0.fileHandle(h.root); $0.string("hello.txt") }, """
            00000000
            \(handle("hello"))
            00000001
            \(fattr(type: 1, mode: 0o644, size: 5, fileid: 3))
            00000001
            \(rootAttr)
            """)
        // a miss still says what the folder looks like (dir_attributes of LOOKUP3resfail)
        try await w.nfs(.lookup, args { $0.fileHandle(h.root); $0.string("missing") }, """
            00000002  // NFS3ERR_NOENT
            00000001
            \(rootAttr)
            """)
        try await w.nfs(.lookup, args { $0.fileHandle(h.root); $0.string(String(repeating: "n", count: 256)) }, """
            0000003F  // NFS3ERR_NAMETOOLONG
            00000001
            \(rootAttr)
            """)

        // ACCESS: the bits that were asked for and are allowed, with the attributes of the object
        try await w.nfs(.access, args { $0.fileHandle(hello); $0.uint32(0x3F) }, """
            00000000
            00000001
            \(fattr(type: 1, mode: 0o644, size: 5, fileid: 3))
            0000000D  // READ, MODIFY, EXTEND
            """)
        try await w.nfs(.access, args { $0.fileHandle(script); $0.uint32(0x3F) }, """
            00000000
            00000001
            \(fattr(type: 1, mode: 0o755, size: 2, fileid: 4))
            0000002D  // READ, MODIFY, EXTEND, EXECUTE
            """)
        try await w.nfs(.access, args { $0.fileHandle(h.root); $0.uint32(0x3F) }, """
            00000000
            00000001
            \(rootAttr)
            0000001F  // READ, LOOKUP, MODIFY, EXTEND, DELETE
            """)
        try await w.nfs(.access, args { $0.fileHandle(h.root); $0.uint32(0x03) }, """
            00000000
            00000001
            \(rootAttr)
            00000003  // only what was asked
            """)
        try await w.nfs(.access, args { $0.fileHandle([9]); $0.uint32(1) }, """
            00002711
            00000000  // no attributes
            """)
    }
}

@Test func readlinkAndReadRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.putLink("/link", to: "/target")
        await h.device.put("/hello.txt", text: "hello")
        let link = try await h.lookup("link")  // 3
        let hello = try await h.lookup("hello.txt")  // 4
        let w = await Wire(h)
        w.name("link", link)
        w.name("hello", hello)
        let linkAttr = fattr(type: 5, mode: 0o777, size: 7, fileid: 3)
        let helloAttr = fattr(type: 1, mode: 0o644, size: 5, fileid: 4)

        // READLINK: the attributes of the link, then the target as a string (7 bytes, one of padding)
        try await w.nfs(.readlink, args { $0.fileHandle(link) }, """
            00000000
            00000001
            \(linkAttr)
            \(padded("/target"))
            """)
        try await w.nfs(.readlink, args { $0.fileHandle(hello) }, """
            00000016  // NFS3ERR_INVAL
            00000001
            \(helloAttr)
            """)

        // READ: attributes, count, eof, then the data as opaque<> (its own length, then the bytes padded to four)
        try await w.nfs(.read, args { $0.fileHandle(hello); $0.uint64(0); $0.uint32(100) }, """
            00000000
            00000001
            \(helloAttr)
            00000005  // count
            00000001  // eof
            00000005  // length of data
            68656C6C 6F000000  // "hello" and 3 bytes of padding
            """)
        try await w.nfs(.read, args { $0.fileHandle(hello); $0.uint64(1); $0.uint32(2) }, """
            00000000
            00000001
            \(helloAttr)
            00000002
            00000000  // not the end
            00000002
            656C0000  // "el" and 2 bytes of padding
            """)
        try await w.nfs(.read, args { $0.fileHandle(hello); $0.uint64(4); $0.uint32(4) }, """
            00000000
            00000001
            \(helloAttr)
            00000001
            00000001
            00000001
            6F000000  // "o" and 3 bytes of padding
            """)
        try await w.nfs(.read, args { $0.fileHandle(hello); $0.uint64(5); $0.uint32(4) }, """
            00000000
            00000001
            \(helloAttr)
            00000000
            00000001  // at the end
            00000000  // no data, no padding
            """)
        try await w.nfs(.read, args { $0.fileHandle(hello); $0.uint64(0); $0.uint32(4) }, """
            00000000
            00000001
            \(helloAttr)
            00000004
            00000000
            00000004
            68656C6C  // exactly four: no padding
            """)
        // READ of a folder: NFS3ERR_ISDIR with the attributes of the object (file_attributes of READ3resfail)
        try await w.nfs(.read, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint32(10) }, """
            00000015
            00000001
            \(rootAttr)
            """)
        try await w.nfs(.read, args { $0.fileHandle([1]); $0.uint64(0); $0.uint32(10) }, """
            00002711
            00000000
            """)
    }
}

// MARK: Changes

@Test func writeCommitAndSetattrRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/hello.txt", text: "hello")
        await h.device.put("/other.txt", text: "abc")
        let hello = try await h.lookup("hello.txt")  // 3
        let other = try await h.lookup("other.txt")  // 4
        let w = await Wire(h)

        // WRITE (unstable): wcc_data (the size before, the attributes after), count, committed = UNSTABLE, the write verifier
        try await w.nfs(.write, args { $0.fileHandle(hello); $0.uint64(5); $0.uint32(2); $0.uint32(0); $0.opaque([0x21, 0x21]) }, """
            00000000
            \(filePre(size: 5))
            00000001
            \(fattr(type: 1, mode: 0o644, size: 7, fileid: 3, times: nowTimes))
            00000002  // count
            00000000  // UNSTABLE
            {verf}
            """)
        // COMMIT: wcc_data (what is staged before, the file as uploaded after), the same verifier
        try await w.nfs(.commit, args { $0.fileHandle(hello); $0.uint64(0); $0.uint32(0) }, """
            00000000
            00000001
            00000000 00000007
            {any:16}
            00000001
            \(fattr(type: 1, mode: 0o644, size: 7, fileid: 3, times: nowTimes))
            {verf}
            """)
        #expect(await h.device.data("/hello.txt") == Data("hello!!".utf8))
        // WRITE with FILE_SYNC is on the device before the reply says so
        try await w.nfs(.write, args { $0.fileHandle(other); $0.uint64(0); $0.uint32(1); $0.uint32(2); $0.opaque([0x58]) }, """
            00000000
            \(filePre(size: 3))
            00000001
            \(fattr(type: 1, mode: 0o644, size: 3, fileid: 4, times: nowTimes))
            00000001
            00000002  // FILE_SYNC
            {verf}
            """)
        #expect(await h.device.data("/other.txt") == Data("Xbc".utf8))
        // errors of WRITE and COMMIT carry the wcc_data too (empty for a handle that is no handle)
        try await w.nfs(.write, args { $0.fileHandle([7]); $0.uint64(0); $0.uint32(1); $0.uint32(0); $0.opaque([1]) }, """
            00002711
            00000000
            00000000
            """)
        try await w.nfs(.commit, args { $0.fileHandle([7]); $0.uint64(0); $0.uint32(0) }, """
            00002711
            00000000
            00000000
            """)
        try await w.nfs(.write, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint32(1); $0.uint32(0); $0.opaque([1]) }, """
            00000015  // NFS3ERR_ISDIR
            \(rootWccUnchanged)
            """)
    }
}

@Test func setattrRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/hello.txt", text: "hello")
        let hello = try await h.lookup("hello.txt")  // 3
        let w = await Wire(h)

        // SETATTR of the mode and the modification time (to 2023-11-14 22:15:00): wcc_data before and after
        var set = XDRWriter()
        set.fileHandle(hello)
        set.bool(true)  // mode
        set.uint32(0o600)
        set.bool(false)  // uid
        set.bool(false)  // gid
        set.bool(false)  // size
        set.uint32(0)  // atime: DONT_CHANGE
        set.uint32(2)  // mtime: SET_TO_CLIENT_TIME
        set.uint32(1_700_000_100)
        set.uint32(0)
        set.bool(false)  // no guard
        try await w.nfs(.setattr, set, """
            00000000
            \(filePre(size: 5))
            00000001
            \(fattr(type: 1, mode: 0o600, size: 5, fileid: 3, times: "6553F164 00000000  6553F164 00000000  6553F164 00000000"))
            """)
        #expect(await h.device.items["/hello.txt"]?.permissions == 0o600)

        // a guard that does not match the ctime: NFS3ERR_NOT_SYNC, with the wcc_data of the unchanged file
        var guarded = XDRWriter()
        guarded.fileHandle(hello)
        guarded.append(NFSTestClient.sattr(mode: 0o644))
        guarded.bool(true)
        guarded.uint32(1)
        guarded.uint32(0)
        try await w.nfs(.setattr, guarded, """
            00002712
            00000001
            00000000 00000005
            6553F164 00000000
            6553F164 00000000
            00000001
            \(fattr(type: 1, mode: 0o600, size: 5, fileid: 3, times: "6553F164 00000000  6553F164 00000000  6553F164 00000000"))
            """)
        // a handle that names nothing
        var bad = XDRWriter()
        bad.fileHandle([1, 2])
        bad.append(NFSTestClient.sattr(mode: 0o644))
        bad.bool(false)
        try await w.nfs(.setattr, bad, """
            00002711
            00000000
            00000000
            """)
    }
}

@Test func createMkdirAndRemoveRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/hello.txt", text: "hello")
        await h.device.putDirectory("/full")
        await h.device.put("/full/inside.txt", text: "x")
        await h.device.putDirectory("/empty")
        let w = await Wire(h)

        // CREATE (GUARDED, mode 0644): the handle and the attributes of the new file, then wcc_data of the folder
        var create = XDRWriter()
        create.fileHandle(h.root)
        create.string("new.txt")
        create.uint32(1)  // GUARDED
        create.append(NFSTestClient.sattr(mode: 0o644))
        let (xid, record) = try await w.send(procedure: 8, create)
        w.name("new", try Wire.handleInReply(record))
        w.verify(record, xid: xid, """
            00000000
            00000001  // a handle follows
            \(handle("new"))
            00000001  // attributes follow
            \(fattr(type: 1, mode: 0o644, size: 0, fileid: 3, times: nowTimes))
            \(rootWccChanged)
            """, line: #_sourceLocation)

        // CREATE of a name that exists with GUARDED: NFS3ERR_EXIST with the folder's wcc_data
        var again = XDRWriter()
        again.fileHandle(h.root)
        again.string("hello.txt")
        again.uint32(1)
        again.append(NFSTestClient.sattr(mode: 0o644))
        try await w.nfs(.create, again, """
            00000011
            \(rootWccTouched)
            """)

        // MKDIR: the same shape, a folder of mode 0775
        let (mkdirXid, mkdirRecord) = try await w.send(procedure: 9, args { $0.fileHandle(h.root); $0.string("sub"); $0.append(NFSTestClient.sattr(mode: 0o775)) })
        w.name("sub", try Wire.handleInReply(mkdirRecord))
        w.verify(mkdirRecord, xid: mkdirXid, """
            00000000
            00000001
            \(handle("sub"))
            00000001
            \(fattr(type: 2, mode: 0o775, nlink: 2, size: 4096, fileid: 5, times: nowTimes))  // 4 went to hello.txt, looked up by the failed CREATE
            \(rootWccTouched)
            """, line: #_sourceLocation)
        try await w.nfs(.mkdir, args { $0.fileHandle(h.root); $0.string("sub"); $0.append(NFSTestClient.sattr(mode: 0o775)) }, """
            00000011
            \(rootWccTouched)
            """)

        // REMOVE and RMDIR: wcc_data of the folder only
        try await w.nfs(.remove, args { $0.fileHandle(h.root); $0.string("hello.txt") }, """
            00000000
            \(rootWccTouched)
            """)
        try await w.nfs(.remove, args { $0.fileHandle(h.root); $0.string("hello.txt") }, """
            00000002  // NFS3ERR_NOENT
            \(rootWccTouched)
            """)
        try await w.nfs(.remove, args { $0.fileHandle(h.root); $0.string("empty") }, """
            00000015  // NFS3ERR_ISDIR
            \(rootWccTouched)
            """)
        try await w.nfs(.rmdir, args { $0.fileHandle(h.root); $0.string("empty") }, """
            00000000
            \(rootWccTouched)
            """)
        try await w.nfs(.rmdir, args { $0.fileHandle(h.root); $0.string("full") }, """
            00000042  // NFS3ERR_NOTEMPTY
            \(rootWccTouched)
            """)
        try await w.nfs(.rmdir, args { $0.fileHandle(h.root); $0.string("new.txt") }, """
            00000014  // NFS3ERR_NOTDIR
            \(rootWccTouched)
            """)
        #expect(await h.device.exists("/hello.txt") == false)
        #expect(await h.device.exists("/empty") == false)
        #expect(await h.device.exists("/full/inside.txt"))
    }
}

@Test func renameRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/a.txt", text: "a")
        await h.device.putDirectory("/dir")
        let w = await Wire(h)
        // RENAME: wcc_data of the source folder, then of the target folder (here the same folder twice)
        try await w.nfs(.rename, args { $0.fileHandle(h.root); $0.string("a.txt"); $0.fileHandle(h.root); $0.string("b.txt") }, """
            00000000
            \(rootWccChanged)
            \(rootWccChanged)
            """)
        #expect(await h.device.data("/b.txt") == Data("a".utf8))
        // errors carry both as well
        try await w.nfs(.rename, args { $0.fileHandle(h.root); $0.string("a.txt"); $0.fileHandle(h.root); $0.string("c.txt") }, """
            00000002  // NFS3ERR_NOENT
            \(rootWccTouched)
            \(rootWccTouched)
            """)
        try await w.nfs(.rename, args { $0.fileHandle(h.root); $0.string("b.txt"); $0.fileHandle([1]); $0.string("c.txt") }, """
            00002711
            \(rootWccTouched)
            00000000
            00000000
            """)
    }
}

@Test func theUnsupportedProceduresAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/hello.txt", text: "hello")
        let hello = try await h.lookup("hello.txt")  // 3
        let w = await Wire(h)
        // SYMLINK, MKNOD: NFS3ERR_NOTSUPP and wcc_data of the folder
        try await w.nfs(.symlink, args { $0.fileHandle(h.root); $0.string("l"); $0.append(NFSTestClient.sattr()); $0.string("/x") }, """
            00002714
            \(rootWccUnchanged)
            """)
        try await w.nfs(.mknod, args { $0.fileHandle(h.root); $0.string("p"); $0.uint32(7); $0.append(NFSTestClient.sattr()) }, """
            00002714
            \(rootWccUnchanged)
            """)
        try await w.nfs(.mknod, args { $0.fileHandle(h.root); $0.string("d"); $0.uint32(3); $0.append(NFSTestClient.sattr()); $0.uint32(1); $0.uint32(2) }, """
            00002714
            \(rootWccUnchanged)
            """)
        // LINK: the attributes of the file, then wcc_data of the folder
        try await w.nfs(.link, args { $0.fileHandle(hello); $0.fileHandle(h.root); $0.string("hard") }, """
            00002714
            00000001
            \(fattr(type: 1, mode: 0o644, size: 5, fileid: 3))
            \(rootWccUnchanged)
            """)
    }
}

// MARK: Directories

@Test func readdirRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/a.txt", text: "hello")
        await h.device.putDirectory("/sub")
        let w = await Wire(h)

        // READDIR from the start: the attributes of the folder, the verifier, "." ".." and the entries sorted by name, each with its
        // cookie (the position after it), then "no more entries" and eof. File ids: 2 for both dots (the root), 3 and 4 by first use.
        try await w.nfs(.readdir, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(4096) }, """
            00000000
            00000001
            \(rootAttr)
            {snap}  // cookieverf
            00000001  \(pair(2))  \(padded("."))  \(pair(1))
            00000001  \(pair(2))  \(padded(".."))  \(pair(2))
            00000001  \(pair(3))  \(padded("a.txt"))  \(pair(3))
            00000001  \(pair(4))  \(padded("sub"))  \(pair(4))
            00000000  // no entry follows
            00000001  // eof
            """)

        // the same with a count that holds two entries: eof is false, and the reply is no larger than the count
        let (xid, record) = try await w.send(procedure: 16, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(172) })
        w.verify(record, xid: xid, """
            00000000
            00000001
            \(rootAttr)
            {snap2}  // the second scan
            00000001  \(pair(2))  \(padded("."))  \(pair(1))
            00000001  \(pair(2))  \(padded(".."))  \(pair(2))
            00000000
            00000000  // more to come
            """, line: #_sourceLocation)
        #expect(record.count - 24 <= 172)

        // the next page continues after the cookie of the last entry, with the verifier that was given
        let second = w.instanceHigh | 2
        try await w.nfs(.readdir, args { $0.fileHandle(h.root); $0.uint64(2); $0.uint64(second); $0.uint32(4096) }, """
            00000000
            00000001
            \(rootAttr)
            {snap2}
            00000001  \(pair(3))  \(padded("a.txt"))  \(pair(3))
            00000001  \(pair(4))  \(padded("sub"))  \(pair(4))
            00000000
            00000001
            """)
        // a cookie after the last entry: no entries and eof
        try await w.nfs(.readdir, args { $0.fileHandle(h.root); $0.uint64(4); $0.uint64(second); $0.uint32(4096) }, """
            00000000
            00000001
            \(rootAttr)
            {snap2}
            00000000
            00000001
            """)
        // errors: a verifier that no scan has (NFS3ERR_BAD_COOKIE), a count too small for one entry (NFS3ERR_TOOSMALL); both with the attributes
        try await w.nfs(.readdir, args { $0.fileHandle(h.root); $0.uint64(2); $0.uint64(77); $0.uint32(4096) }, """
            00002713
            00000001
            \(rootAttr)
            """)
        try await w.nfs(.readdir, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(100) }, """
            00002715
            00000001
            \(rootAttr)
            """)
        try await w.nfs(.readdir, args { $0.fileHandle([1, 2, 3]); $0.uint64(0); $0.uint64(0); $0.uint32(4096) }, """
            00002711
            00000000
            """)
    }
}

@Test func readdirplusRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        await h.device.put("/a.txt", text: "hello")
        await h.device.putDirectory("/sub")
        let a = try await h.lookup("a.txt")  // 3
        let sub = try await h.lookup("sub")  // 4
        let w = await Wire(h)
        w.name("a", a)
        w.name("sub", sub)
        // READDIRPLUS: each entry has the attributes and the handle after its cookie; ".." has no handle
        try await w.nfs(.readdirplus, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(4096); $0.uint32(8192) }, """
            00000000
            00000001
            \(rootAttr)
            {snap}
            00000001  \(pair(2))  \(padded("."))  \(pair(1))
            00000001  \(rootAttr)
            00000001  \(handle("root"))
            00000001  \(pair(2))  \(padded(".."))  \(pair(2))
            00000001  \(rootAttr)
            00000000  // no handle
            00000001  \(pair(3))  \(padded("a.txt"))  \(pair(3))
            00000001  \(fattr(type: 1, mode: 0o644, size: 5, fileid: 3))
            00000001  \(handle("a"))
            00000001  \(pair(4))  \(padded("sub"))  \(pair(4))
            00000001  \(fattr(type: 2, mode: 0o775, nlink: 2, size: 4096, fileid: 4))
            00000001  \(handle("sub"))
            00000000
            00000001
            """)
        // a maxcount that holds the two dots only: eof is false and the reply fits (each entry here takes 28 + 120 bytes)
        let twoDots = """
            00000000
            00000001
            \(rootAttr)
            {snap2}
            00000001  \(pair(2))  \(padded("."))  \(pair(1))
            00000001  \(rootAttr)
            00000001  \(handle("root"))
            00000001  \(pair(2))  \(padded(".."))  \(pair(2))
            00000001  \(rootAttr)
            00000000  // no handle for ".."
            00000000  // no entry follows
            00000000  // more to come
            """
        let (xid, record) = try await w.send(procedure: 17, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(4096); $0.uint32(500) })
        #expect(record.count - 24 <= 500)
        w.verify(record, xid: xid, twoDots, line: #_sourceLocation)
        // dircount counts only the ids, names and cookies: 56 bytes hold both dots and not a third entry
        let (xid2, record2) = try await w.send(procedure: 17, args { $0.fileHandle(h.root); $0.uint64(0); $0.uint64(0); $0.uint32(56); $0.uint32(8192) })
        w.name("snap2", Golden.be(w.instanceHigh | 3))
        w.verify(record2, xid: xid2, twoDots, line: #_sourceLocation)
    }
}

// MARK: File system information

@Test func fsstatFsinfoAndPathconfRepliesAreByteExact() async throws {
    try await Harness.run(options: options) { (h) async throws in
        let w = await Wire(h)
        // FSSTAT: total, free and available bytes (64 GiB, 20 GiB twice), then total, free and available files (2^24, and what is left of
        // them after the one file id in use), invarsec
        try await w.nfs(.fsstat, args { $0.fileHandle(h.root) }, """
            00000000
            00000001
            \(rootAttr)
            00000010 00000000  // tbytes 64 GiB
            00000005 00000000  // fbytes 20 GiB
            00000005 00000000  // abytes
            00000000 01000000  // tfiles 2^24
            00000000 00FFFFFF  // ffiles
            00000000 00FFFFFF  // afiles
            00000000  // invarsec
            """)
        // FSINFO: rtmax rtpref rtmult wtmax wtpref wtmult dtpref maxfilesize time_delta properties
        try await w.nfs(.fsinfo, args { $0.fileHandle(h.root) }, """
            00000000
            00000001
            \(rootAttr)
            00100000  // rtmax 1 MiB
            00100000  // rtpref
            00001000  // rtmult
            00100000  // wtmax
            00100000  // wtpref
            00001000  // wtmult
            00008000  // dtpref 32 KiB
            7FFFFFFF FFFFFFFF  // maxfilesize
            00000001 00000000  // time_delta 1 s
            00000018  // FSF3_HOMOGENEOUS | FSF3_CANSETTIME
            """)
        // PATHCONF: linkmax, name_max, no_trunc, chown_restricted, case_insensitive, case_preserving
        try await w.nfs(.pathconf, args { $0.fileHandle(h.root) }, """
            00000000
            00000001
            \(rootAttr)
            00000001  // linkmax
            000000FF  // name_max
            00000001  // no_trunc
            00000001  // chown_restricted
            00000000  // case_insensitive
            00000001  // case_preserving
            """)
        for procedure: NFSProgram.Procedure in [.fsstat, .fsinfo, .pathconf] {
            try await w.nfs(procedure, args { $0.fileHandle([5, 5, 5]) }, """
                00002711
                00000000
                """)
        }
    }
}

// MARK: Sizes

@Test func repliesNeverExceedWhatTheClientAskedFor() async throws {
    try await Harness.run(options: Harness.tuned { $0.ownerUID = 501; $0.maxTransferSize = 64 << 10 }) { (h) async throws in
        await h.device.put("/big.bin", pattern(300_000))
        for index in 0..<2000 { await h.device.put("/many/file-with-a-longer-name-\(index).txt", Data()) }
        let big = try await h.lookup("big.bin")
        let many = try await h.lookup("many")
        let w = await Wire(h)

        // a READ is capped at rtmax whatever the client says, and the data is the start of the file
        let (_, huge) = try await w.send(procedure: 6, args { $0.fileHandle(big); $0.uint64(0); $0.uint32(.max) })
        #expect(huge.count <= (64 << 10) + 256, "\(huge.count)")
        var reader = XDRReader(huge)
        for _ in 0..<6 { _ = try reader.uint32() }
        #expect(try reader.uint32() == 0)  // status
        #expect(try reader.bool())  // attributes follow
        reader.skipForTest(84)
        #expect(try reader.uint32() == 64 << 10)
        #expect(try reader.bool() == false)
        #expect(try reader.opaque(maxLength: 1 << 20) == Array(pattern(300_000).prefix(64 << 10)))

        // READDIR and READDIRPLUS give a page that fits the count, however large a count is asked for, and the pages add up
        for plus in [false, true] {
            var names: [String] = []
            var cookie: UInt64 = 0
            var verifier: UInt64 = 0
            while true {
                let (_, record) = try await w.send(procedure: plus ? 17 : 16, args {
                    $0.fileHandle(many)
                    $0.uint64(cookie)
                    $0.uint64(verifier)
                    if plus { $0.uint32(.max) }
                    $0.uint32(.max)
                })
                #expect(record.count <= (64 << 10) + 256, "\(record.count)")
                var r = XDRReader(record)
                for _ in 0..<6 { _ = try r.uint32() }
                #expect(try r.uint32() == 0)
                #expect(try r.bool())
                r.skipForTest(84)
                verifier = try r.uint64()
                var eof = false
                while true {
                    guard try r.bool() else {
                        eof = try r.bool()
                        break
                    }
                    _ = try r.uint64()
                    names.append(try r.string(maxLength: 255))
                    cookie = try r.uint64()
                    if plus {
                        if try r.bool() { r.skipForTest(84) }
                        if try r.bool() { _ = try r.opaque(maxLength: 64) }
                    }
                }
                if eof { break }
            }
            #expect(names.count == 2002, "plus \(plus): \(names.count)")
        }
    }
}

extension XDRReader {
    fileprivate mutating func skipForTest(_ count: Int) {
        try! skip(count)
    }
}
