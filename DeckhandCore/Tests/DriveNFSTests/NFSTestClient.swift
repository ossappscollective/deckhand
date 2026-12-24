import Darwin
import DriveKit
import Foundation
import Synchronization
@testable import DriveNFS

/// A bare NFS v3 / MOUNT client over TCP with record marking, for the tests (blocking sockets on a queue of its own, so a test
/// never parks a thread of the cooperative pool).
final class NFSTestClient: Sendable {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// A reply the way the RPC layer sees it.
    struct Reply {
        enum Kind: Equatable {
            case success
            case progUnavail, progMismatch(UInt32, UInt32), procUnavail, garbageArgs, systemErr
            case rpcMismatch(UInt32, UInt32)
            case authError(UInt32)
        }

        var xid: UInt32
        var kind: Kind
        var body: XDRReader
    }

    struct FileAttr: Equatable {
        var type: UInt32
        var mode: UInt32
        var nlink: UInt32
        var uid: UInt32
        var gid: UInt32
        var size: UInt64
        var used: UInt64
        var fsid: UInt64
        var fileid: UInt64
        var mtime: NFSTime
    }

    struct Wcc {
        var pre: (size: UInt64, mtime: NFSTime)?
        var post: FileAttr?
    }

    let fd: Int32
    private let closed = Mutex(false)
    /// The path of the mount of the server on `port` (the secret and the name of the volume; `/` for an open one): what `mount()` asks for.
    let mountPath: String
    private let queue = DispatchQueue(label: "nfs-test-client")
    private let nextXid = Mutex<UInt32>(0x1000)

    init(port: UInt16) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(description: "socket") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            Darwin.close(fd)
            throw Failure(description: "connect: \(String(cString: strerror(errno)))")
        }
        var timeout = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        self.fd = fd
        self.mountPath = NFSMountPaths.path(forPort: port) ?? "/"
    }

    /// Closes the socket. Safe to call twice (the descriptor number could be someone else's by then); `deinit` calls it too, so a test
    /// that throws half-way leaves no socket behind.
    func close() {
        let first = closed.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { Darwin.close(fd) }
    }

    deinit { close() }

    func freshXid() -> UInt32 {
        nextXid.withLock {
            $0 += 1
            return $0
        }
    }

    // MARK: Raw

    func sendRaw(_ bytes: [UInt8]) async throws {
        try await onQueue { [fd] in
            var done = 0
            while done < bytes.count {
                let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, bytes.count - done) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Failure(description: "write: \(String(cString: strerror(errno)))")
                }
                done += n
            }
        }
    }

    /// The next whole record from the server; `nil` when it closed the connection.
    func readRecord() async throws -> [UInt8]? {
        try await onQueue { [fd] in
            var record: [UInt8] = []
            while true {
                guard let header = Self.readExactly(fd, 4) else { return nil }
                let word = UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3])
                guard let fragment = Self.readExactly(fd, Int(word & 0x7fff_ffff)) else { return nil }
                record.append(contentsOf: fragment)
                if word & 0x8000_0000 != 0 { return record }
            }
        }
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, count - done) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            done += n
        }
        return out
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    // MARK: RPC

    static func callBytes(
        xid: UInt32, program: UInt32, version: UInt32, procedure: UInt32, args: XDRWriter = XDRWriter(), authSys: Bool = true,
        rpcVersion: UInt32 = 2
    ) -> [UInt8] {
        var out = XDRWriter()
        out.uint32(xid)
        out.uint32(0)
        out.uint32(rpcVersion)
        out.uint32(program)
        out.uint32(version)
        out.uint32(procedure)
        if authSys {
            var cred = XDRWriter()
            cred.uint32(1234)
            cred.string("test-client")
            cred.uint32(501)
            cred.uint32(20)
            cred.uint32(1)
            cred.uint32(20)
            out.uint32(1)
            out.opaque(cred.bytes)
        } else {
            out.uint32(0)
            out.uint32(0)
        }
        out.uint32(0)  // verifier
        out.uint32(0)
        out.append(args)
        return out.bytes
    }

    static func parseReply(_ record: [UInt8]) throws -> Reply {
        var r = XDRReader(record)
        let xid = try r.uint32()
        guard try r.uint32() == 1 else { throw Failure(description: "not a reply") }
        if try r.uint32() == 1 {  // denied
            if try r.uint32() == 0 {
                return Reply(xid: xid, kind: .rpcMismatch(try r.uint32(), try r.uint32()), body: r)
            }
            return Reply(xid: xid, kind: .authError(try r.uint32()), body: r)
        }
        _ = try r.uint32()  // verifier flavor
        _ = try r.opaque(maxLength: 400)
        let kind: Reply.Kind
        switch try r.uint32() {
        case 0: kind = .success
        case 1: kind = .progUnavail
        case 2: kind = .progMismatch(try r.uint32(), try r.uint32())
        case 3: kind = .procUnavail
        case 4: kind = .garbageArgs
        default: kind = .systemErr
        }
        return Reply(xid: xid, kind: kind, body: r)
    }

    @discardableResult
    func call(program: UInt32 = 100003, version: UInt32 = 3, procedure: UInt32, args: XDRWriter = XDRWriter(), authSys: Bool = true) async throws -> Reply {
        let xid = freshXid()
        let bytes = Self.callBytes(xid: xid, program: program, version: version, procedure: procedure, args: args, authSys: authSys)
        try await sendRaw(RecordAssembler.frame(bytes))
        guard let record = try await readRecord() else { throw Failure(description: "connection closed") }
        let reply = try Self.parseReply(record)
        guard reply.xid == xid else { throw Failure(description: "xid \(reply.xid) instead of \(xid)") }
        return reply
    }

    /// A successful call: the body after the RPC header.
    func run(_ procedure: NFSProgram.Procedure, _ args: XDRWriter = XDRWriter()) async throws -> XDRReader {
        let reply = try await call(procedure: procedure.rawValue, args: args)
        guard reply.kind == .success else { throw Failure(description: "rpc \(reply.kind)") }
        return reply.body
    }

    // MARK: Decoding

    static func attr(_ r: inout XDRReader) throws -> FileAttr {
        let type = try r.uint32()
        let mode = try r.uint32()
        let nlink = try r.uint32()
        let uid = try r.uint32()
        let gid = try r.uint32()
        let size = try r.uint64()
        let used = try r.uint64()
        _ = try r.uint64()  // rdev
        let fsid = try r.uint64()
        let fileid = try r.uint64()
        _ = try r.nfsTime()
        let mtime = try r.nfsTime()
        _ = try r.nfsTime()
        return FileAttr(type: type, mode: mode, nlink: nlink, uid: uid, gid: gid, size: size, used: used, fsid: fsid, fileid: fileid, mtime: mtime)
    }

    static func postOp(_ r: inout XDRReader) throws -> FileAttr? {
        try r.bool() ? try attr(&r) : nil
    }

    static func wcc(_ r: inout XDRReader) throws -> Wcc {
        var pre: (UInt64, NFSTime)?
        if try r.bool() {
            let size = try r.uint64()
            let mtime = try r.nfsTime()
            _ = try r.nfsTime()
            pre = (size, mtime)
        }
        return Wcc(pre: pre.map { ($0.0, $0.1) }, post: try postOp(&r))
    }

    static func status(_ r: inout XDRReader) throws -> NFSStat {
        let raw = try r.uint32()
        guard let status = NFSStat(rawValue: raw) else { throw Failure(description: "unknown status \(raw)") }
        return status
    }

    // MARK: NFS procedures

    struct Looked {
        var status: NFSStat
        var handle: [UInt8] = []
        var attr: FileAttr?
        var dirAttr: FileAttr?
    }

    func mount(path: String? = nil) async throws -> (status: UInt32, handle: [UInt8], flavors: [UInt32]) {
        var args = XDRWriter()
        args.string(path ?? mountPath)
        let reply = try await call(program: 100005, version: 3, procedure: 1, args: args)
        var r = reply.body
        let status = try r.uint32()
        guard status == 0 else { return (status, [], []) }
        let handle = try r.opaque(maxLength: 64)
        var flavors: [UInt32] = []
        for _ in 0..<(try r.uint32()) { flavors.append(try r.uint32()) }
        return (0, handle, flavors)
    }

    func getattr(_ handle: [UInt8]) async throws -> (NFSStat, FileAttr?) {
        var args = XDRWriter()
        args.fileHandle(handle)
        var r = try await run(.getattr, args)
        let status = try Self.status(&r)
        return (status, status == .ok ? try Self.attr(&r) : nil)
    }

    func lookup(_ dir: [UInt8], _ name: String) async throws -> Looked {
        var args = XDRWriter()
        args.fileHandle(dir)
        args.string(name)
        var r = try await run(.lookup, args)
        let status = try Self.status(&r)
        if status == .ok {
            let handle = try r.opaque(maxLength: 64)
            return Looked(status: status, handle: handle, attr: try Self.postOp(&r), dirAttr: try Self.postOp(&r))
        }
        return Looked(status: status, dirAttr: try Self.postOp(&r))
    }

    /// The handle of `path` ("a/b/c") by lookups from `root`.
    func resolve(_ root: [UInt8], _ path: String) async throws -> [UInt8] {
        var handle = root
        for part in path.split(separator: "/") {
            let found = try await lookup(handle, String(part))
            guard found.status == .ok else { throw Failure(description: "lookup \(part): \(found.status)") }
            handle = found.handle
        }
        return handle
    }

    func access(_ handle: [UInt8], _ bits: UInt32) async throws -> (NFSStat, UInt32) {
        var args = XDRWriter()
        args.fileHandle(handle)
        args.uint32(bits)
        var r = try await run(.access, args)
        let status = try Self.status(&r)
        _ = try Self.postOp(&r)
        return (status, status == .ok ? try r.uint32() : 0)
    }

    func readlink(_ handle: [UInt8]) async throws -> (NFSStat, String?) {
        var args = XDRWriter()
        args.fileHandle(handle)
        var r = try await run(.readlink, args)
        let status = try Self.status(&r)
        _ = try Self.postOp(&r)
        return (status, status == .ok ? try r.string(maxLength: 1024) : nil)
    }

    struct ReadResult {
        var status: NFSStat
        var data: Data = Data()
        var eof = false
        var attr: FileAttr?
    }

    func read(_ handle: [UInt8], offset: UInt64, count: UInt32) async throws -> ReadResult {
        var args = XDRWriter()
        args.fileHandle(handle)
        args.uint64(offset)
        args.uint32(count)
        var r = try await run(.read, args)
        let status = try Self.status(&r)
        let attr = try Self.postOp(&r)
        guard status == .ok else { return ReadResult(status: status, attr: attr) }
        let n = try r.uint32()
        let eof = try r.bool()
        let data = try r.opaque(maxLength: 1 << 21)
        guard Int(n) == data.count else { throw Failure(description: "count \(n) vs \(data.count)") }
        return ReadResult(status: status, data: Data(data), eof: eof, attr: attr)
    }

    struct WriteResult {
        var status: NFSStat
        var wcc: Wcc
        var count: UInt32 = 0
        var committed: UInt32 = 0
        var verifier: UInt64 = 0
    }

    func write(_ handle: [UInt8], offset: UInt64, _ data: Data, stable: UInt32 = 0) async throws -> WriteResult {
        var args = XDRWriter()
        args.fileHandle(handle)
        args.uint64(offset)
        args.uint32(UInt32(data.count))
        args.uint32(stable)
        args.opaque(data)
        var r = try await run(.write, args)
        let status = try Self.status(&r)
        let wcc = try Self.wcc(&r)
        guard status == .ok else { return WriteResult(status: status, wcc: wcc) }
        return WriteResult(status: status, wcc: wcc, count: try r.uint32(), committed: try r.uint32(), verifier: try r.uint64())
    }

    func commit(_ handle: [UInt8]) async throws -> (NFSStat, UInt64) {
        var args = XDRWriter()
        args.fileHandle(handle)
        args.uint64(0)
        args.uint32(0)
        var r = try await run(.commit, args)
        let status = try Self.status(&r)
        _ = try Self.wcc(&r)
        return (status, status == .ok ? try r.uint64() : 0)
    }

    static func sattr(mode: UInt32? = nil, size: UInt64? = nil, mtime: NFSTime? = nil) -> XDRWriter {
        var out = XDRWriter()
        if let mode {
            out.bool(true)
            out.uint32(mode)
        } else {
            out.bool(false)
        }
        out.bool(false)  // uid
        out.bool(false)  // gid
        if let size {
            out.bool(true)
            out.uint64(size)
        } else {
            out.bool(false)
        }
        out.uint32(0)  // atime: don't change
        if let mtime {
            out.uint32(2)
            out.nfsTime(mtime)
        } else {
            out.uint32(0)
        }
        return out
    }

    func setattr(_ handle: [UInt8], mode: UInt32? = nil, size: UInt64? = nil, mtime: NFSTime? = nil, guardCtime: NFSTime? = nil) async throws -> (NFSStat, Wcc) {
        var args = XDRWriter()
        args.fileHandle(handle)
        args.append(Self.sattr(mode: mode, size: size, mtime: mtime))
        if let guardCtime {
            args.bool(true)
            args.nfsTime(guardCtime)
        } else {
            args.bool(false)
        }
        var r = try await run(.setattr, args)
        let status = try Self.status(&r)
        return (status, try Self.wcc(&r))
    }

    struct Created {
        var status: NFSStat
        var handle: [UInt8] = []
        var attr: FileAttr?
        var dirWcc: Wcc
    }

    /// `how`: 0 UNCHECKED, 1 GUARDED, 2 EXCLUSIVE (with `verifier`).
    func create(_ dir: [UInt8], _ name: String, how: UInt32 = 1, mode: UInt32 = 0o644, size: UInt64? = nil, verifier: UInt64 = 0) async throws -> Created {
        var args = XDRWriter()
        args.fileHandle(dir)
        args.string(name)
        args.uint32(how)
        if how == 2 {
            args.uint64(verifier)
        } else {
            args.append(Self.sattr(mode: mode, size: size))
        }
        return try await created(try await run(.create, args))
    }

    func mkdir(_ dir: [UInt8], _ name: String) async throws -> Created {
        var args = XDRWriter()
        args.fileHandle(dir)
        args.string(name)
        args.append(Self.sattr(mode: 0o755))
        return try await created(try await run(.mkdir, args))
    }

    private func created(_ body: XDRReader) async throws -> Created {
        var r = body
        let status = try Self.status(&r)
        if status == .ok {
            let handle = try r.bool() ? try r.opaque(maxLength: 64) : []
            let attr = try Self.postOp(&r)
            return Created(status: status, handle: handle, attr: attr, dirWcc: try Self.wcc(&r))
        }
        return Created(status: status, dirWcc: try Self.wcc(&r))
    }

    func remove(_ dir: [UInt8], _ name: String, directory: Bool = false) async throws -> (NFSStat, Wcc) {
        var args = XDRWriter()
        args.fileHandle(dir)
        args.string(name)
        var r = try await run(directory ? .rmdir : .remove, args)
        let status = try Self.status(&r)
        return (status, try Self.wcc(&r))
    }

    func rename(_ from: [UInt8], _ fromName: String, _ to: [UInt8], _ toName: String) async throws -> NFSStat {
        var args = XDRWriter()
        args.fileHandle(from)
        args.string(fromName)
        args.fileHandle(to)
        args.string(toName)
        var r = try await run(.rename, args)
        return try Self.status(&r)
    }

    struct DirPage {
        var status: NFSStat
        var verifier: UInt64 = 0
        var entries: [(fileid: UInt64, name: String, cookie: UInt64, attr: FileAttr?, handle: [UInt8]?)] = []
        var eof = false
        var bytes = 0
    }

    func readdir(_ dir: [UInt8], plus: Bool, cookie: UInt64 = 0, verifier: UInt64 = 0, dirCount: UInt32 = 8192, maxCount: UInt32 = 32768) async throws -> DirPage {
        var args = XDRWriter()
        args.fileHandle(dir)
        args.uint64(cookie)
        args.uint64(verifier)
        if plus {
            args.uint32(dirCount)
            args.uint32(maxCount)
        } else {
            args.uint32(maxCount)
        }
        let reply = try await call(procedure: plus ? 17 : 16, args: args)
        var r = reply.body
        let total = r.remaining
        let status = try Self.status(&r)
        _ = try Self.postOp(&r)
        guard status == .ok else { return DirPage(status: status) }
        var page = DirPage(status: status, verifier: try r.uint64())
        while try r.bool() {
            let fileid = try r.uint64()
            let name = try r.string(maxLength: 1024)
            let next = try r.uint64()
            var attr: FileAttr?
            var handle: [UInt8]?
            if plus {
                attr = try Self.postOp(&r)
                handle = try r.bool() ? try r.opaque(maxLength: 64) : nil
            }
            page.entries.append((fileid, name, next, attr, handle))
        }
        page.eof = try r.bool()
        page.bytes = total
        return page
    }

    /// Every entry of a directory by paging, with the entries of each page.
    func readAll(_ dir: [UInt8], plus: Bool, dirCount: UInt32 = 8192, maxCount: UInt32 = 32768) async throws -> (names: [String], pages: Int, handles: [String: [UInt8]]) {
        var names: [String] = []
        var handles: [String: [UInt8]] = [:]
        var cookie: UInt64 = 0
        var verifier: UInt64 = 0
        var pages = 0
        while true {
            let page = try await readdir(dir, plus: plus, cookie: cookie, verifier: verifier, dirCount: dirCount, maxCount: maxCount)
            guard page.status == .ok else { throw Failure(description: "readdir: \(page.status)") }
            pages += 1
            verifier = page.verifier
            for entry in page.entries {
                if entry.name != "." && entry.name != ".." { names.append(entry.name) }
                if let handle = entry.handle { handles[entry.name] = handle }
                cookie = entry.cookie
            }
            if page.eof { break }
            guard !page.entries.isEmpty else { throw Failure(description: "empty page without eof") }
        }
        return (names, pages, handles)
    }

    func fsstat(_ handle: [UInt8]) async throws -> (total: UInt64, free: UInt64)? {
        var args = XDRWriter()
        args.fileHandle(handle)
        var r = try await run(.fsstat, args)
        guard try Self.status(&r) == .ok else { return nil }
        _ = try Self.postOp(&r)
        let total = try r.uint64()
        let free = try r.uint64()
        return (total, free)
    }
}

/// Where the exports of the tests stage what clients write: one folder for the whole test process, taken away when it ends, so a run
/// of the suite leaves nothing in the temporary folder (an export removes its own folder when it shuts down cleanly; a test that
/// ends otherwise, or never stops its server, would leave it). `Harness.run` uses a folder of its own and removes it at once.
enum TestStaging {
    static let base: URL = {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dh-nfs-tests-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: TestStaging.base) }
        return url
    }()

    static func makeFolder() -> URL {
        let url = base.appendingPathComponent("run-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// A server on a fake device with one client, torn down by `run`'s end.
struct Harness {
    let device: FakeDevice
    let export: NFSExport
    let server: NFSServer
    let client: NFSTestClient
    let port: UInt16
    let root: [UInt8]

    static var defaults: NFSExportOptions {
        var options = NFSExportOptions()
        options.idleFlushDelay = .milliseconds(300)
        options.attributeCacheTime = .seconds(30)
        options.negativeCacheTime = .seconds(30)
        options.stagingDirectory = TestStaging.base
        return options
    }

    static func tuned(_ change: (inout NFSExportOptions) -> Void) -> NFSExportOptions {
        var options = defaults
        change(&options)
        return options
    }

    static func run(rootPath: String = "/", directories: [String] = [], options: NFSExportOptions = Harness.defaults, inFlight: Int = 32, _ body: (Harness) async throws -> Void) async throws {
        let device = FakeDevice()
        for directory in directories { await device.putDirectory(directory) }
        var options = options
        let staging = TestStaging.makeFolder()
        defer { try? FileManager.default.removeItem(at: staging) }
        if options.stagingDirectory == TestStaging.base { options.stagingDirectory = staging }
        let export = NFSExport(fileSystem: device, rootPath: rootPath, options: options)
        let server = NFSServer(export: export, maxRequestsInFlight: inFlight, displayName: "Pixel 8")
        let port = try await server.start()
        let client = try NFSTestClient(port: port)
        do {
            let mounted = try await client.mount()
            let harness = Harness(device: device, export: export, server: server, client: client, port: port, root: mounted.handle)
            try await body(harness)
        } catch {
            client.close()
            await server.stop()
            throw error
        }
        client.close()
        await server.stop()
    }

    func lookup(_ path: String) async throws -> [UInt8] {
        try await client.resolve(root, path)
    }

    /// Polls until `condition` holds, for up to `seconds`.
    func eventually(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }
}
