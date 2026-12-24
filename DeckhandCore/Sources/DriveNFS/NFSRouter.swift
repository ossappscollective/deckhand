import Foundation
import Synchronization

/// Counters of a running server.
public struct NFSServerStats: Equatable, Sendable {
    /// RPC calls answered (any program, any outcome).
    public var requests = 0
    public var bytesIn = 0
    public var bytesOut = 0
    /// Files with data that is not on the device yet.
    public var pendingWrites = 0
    /// Calls that ended in a status other than OK and NOENT (a lookup that finds nothing is not a problem), RPC level rejections,
    /// and connections dropped for sending garbage.
    public var errors = 0
    public var connections = 0
    /// Calls served again from the duplicate request cache instead of being run twice.
    public var duplicates = 0
}

final class ServerCounters: Sendable {
    private struct Values {
        var requests = 0
        var bytesIn = 0
        var bytesOut = 0
        var errors = 0
        var connections = 0
        var duplicates = 0
    }

    private let values = Mutex(Values())

    func request() { values.withLock { $0.requests += 1 } }
    func received(_ count: Int) { values.withLock { $0.bytesIn += count } }
    func sent(_ count: Int) { values.withLock { $0.bytesOut += count } }
    func error() { values.withLock { $0.errors += 1 } }
    func duplicate() { values.withLock { $0.duplicates += 1 } }
    func connection(_ delta: Int) { values.withLock { $0.connections += delta } }

    func snapshot(pendingWrites: Int) -> NFSServerStats {
        values.withLock {
            NFSServerStats(
                requests: $0.requests, bytesIn: $0.bytesIn, bytesOut: $0.bytesOut, pendingWrites: pendingWrites, errors: $0.errors,
                connections: $0.connections, duplicates: $0.duplicates)
        }
    }
}

/// Remembers the replies of the calls that must not run twice (a client that did not get the reply sends the call again), by
/// client, xid, procedure and a digest of the call. A call that is still running when its copy arrives is not started again: the
/// copy waits for the answer.
final class DuplicateRequestCache: Sendable {
    struct Key: Hashable {
        var client: String
        var xid: UInt32
        var procedure: UInt32
        var digest: UInt64

        init(client: String, xid: UInt32, procedure: UInt32, record: [UInt8]) {
            self.client = client
            self.xid = xid
            self.procedure = procedure
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in record.prefix(512) {
                hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
            }
            self.digest = hash ^ UInt64(record.count)
        }
    }

    private enum Entry {
        case running(Task<[UInt8], Never>)
        case done([UInt8], ContinuousClock.Instant)
    }

    private struct State {
        var entries: [Key: Entry] = [:]
        var order: [Key] = []
    }

    private let state = Mutex(State())
    private let capacity: Int
    private let lifetime: Duration

    init(capacity: Int = 1024, lifetime: Duration = .seconds(120)) {
        self.capacity = capacity
        self.lifetime = lifetime
    }

    var count: Int { state.withLock { $0.entries.count } }

    /// Runs `work` unless the same call already ran (or is running); `isDuplicate` is told which.
    func run(_ key: Key, isDuplicate: @Sendable () -> Void, _ work: @escaping @Sendable () async -> [UInt8]) async -> [UInt8] {
        enum Decision {
            case replay([UInt8])
            case wait(Task<[UInt8], Never>)
            case own(Task<[UInt8], Never>)
        }
        let decision: Decision = state.withLock { state in
            if let entry = state.entries[key] {
                switch entry {
                case .done(let reply, let time):
                    if .now < time + lifetime { return .replay(reply) }
                case .running(let task):
                    return .wait(task)
                }
            }
            let task = Task { await work() }
            if state.entries[key] == nil { state.order.append(key) }
            state.entries[key] = .running(task)
            return .own(task)
        }
        switch decision {
        case .replay(let reply):
            isDuplicate()
            return reply
        case .wait(let task):
            isDuplicate()
            return await task.value
        case .own(let task):
            let reply = await task.value
            state.withLock { state in
                state.entries[key] = .done(reply, .now)
                while state.order.count > capacity {
                    let oldest = state.order.removeFirst()
                    if case .running = state.entries[oldest] {
                        state.order.append(oldest)
                        break
                    }
                    state.entries[oldest] = nil
                }
            }
            return reply
        }
    }
}

/// Set by the router when a call shows that its sender is a client of the mount (see `NFSRouter.process`).
final class Trust: Sendable {
    private let flag = Mutex(false)
    func set() { flag.withLock { $0 = true } }
    var isSet: Bool { flag.withLock { $0 } }
}

/// Turns RPC records into replies: the mount program, the NFS program and what goes wrong in between.
final class NFSRouter: Sendable {
    let export: NFSExport
    let counters: ServerCounters
    let cache = DuplicateRequestCache()
    private let mounts = Mutex<[String: Set<String>]>([:])
    /// What MNT is answered for: `/` (any path of slashes: an open export) or the one path of the mount.
    let mountPath: String
    /// With a mount path of the secret kind: the name that may follow it (`/<secret>/<name>`, the path the kernel mounts, so that the
    /// volume is called by it). The secret alone is answered too.
    let volumeName: String?

    init(export: NFSExport, counters: ServerCounters, mountPath: String = "/", volumeName: String? = nil) {
        self.export = export
        self.counters = counters
        self.mountPath = mountPath
        self.volumeName = volumeName
    }

    var mountedClients: [String: Set<String>] { mounts.withLock { $0 } }

    /// The reply for one record, or `nil` when there is nothing to answer. `trust` is set when the call proved that its sender knows what
    /// only the mount knows (the mount path, or a file handle): such a connection is the client, not a process that found the port.
    func process(_ record: [UInt8], peer: String, trust: Trust? = nil) async -> [UInt8]? {
        switch RPCParser.parse(record) {
        case .drop:
            counters.error()
            return nil
        case .reply(let reply):
            counters.request()
            counters.error()
            return reply
        case .call(let call):
            counters.request()
            return await dispatch(call, record: record, peer: peer, trust: trust)
        }
    }

    private func dispatch(_ call: RPCCall, record: [UInt8], peer: String, trust: Trust?) async -> [UInt8] {
        switch call.program {
        case NFSProgram.nfs:
            guard call.version == NFSProgram.version else {
                counters.error()
                return RPC.accepted(xid: call.xid, stat: .progMismatch, mismatch: 3...3)
            }
            guard call.procedure < NFSProgram.procedureCount else {
                counters.error()
                return RPC.accepted(xid: call.xid, stat: .procUnavail)
            }
            if Self.isNonIdempotent(call.procedure) {
                let key = DuplicateRequestCache.Key(client: peer, xid: call.xid, procedure: call.procedure, record: record)
                return await cache.run(key, isDuplicate: { self.counters.duplicate() }) { await self.runNFS(call, trust: trust) }
            }
            return await runNFS(call, trust: trust)
        case NFSProgram.mount:
            guard call.version == NFSProgram.version else {
                counters.error()
                return RPC.accepted(xid: call.xid, stat: .progMismatch, mismatch: 3...3)
            }
            guard call.procedure <= NFSProgram.MountProcedure.export.rawValue else {
                counters.error()
                return RPC.accepted(xid: call.xid, stat: .procUnavail)
            }
            return await runMount(call, peer: peer, trust: trust)
        default:
            counters.error()
            return RPC.accepted(xid: call.xid, stat: .progUnavail)
        }
    }

    /// CREATE, MKDIR and the others that give a different answer the second time (EXIST, NOENT) when a retransmit runs twice.
    static func isNonIdempotent(_ procedure: UInt32) -> Bool {
        switch NFSProgram.Procedure(rawValue: procedure) {
        case .setattr, .create, .mkdir, .symlink, .mknod, .remove, .rmdir, .rename, .link: true
        default: false
        }
    }

    private func runNFS(_ call: RPCCall, trust: Trust?) async -> [UInt8] {
        do {
            let body = try await export.handle(procedure: call.procedure, arguments: call.arguments)
            if call.procedure != 0, body.count >= 4 {
                let status = UInt32(body[0]) << 24 | UInt32(body[1]) << 16 | UInt32(body[2]) << 8 | UInt32(body[3])
                if status != NFSStat.ok.rawValue, status != NFSStat.noent.rawValue { counters.error() }
                // A handle that resolves is known only to a client that mounted (or to a mount of an earlier server: stale).
                if status != NFSStat.badHandle.rawValue, status != NFSStat.stale.rawValue { trust?.set() }
            }
            return RPC.accepted(xid: call.xid, stat: .success, body: body)
        } catch {
            counters.error()
            return RPC.accepted(xid: call.xid, stat: .garbageArgs)
        }
    }

    // MARK: Mount protocol

    private enum MountStatus: UInt32 {
        case ok = 0, noent = 2, io = 5, acces = 13, notDir = 20, inval = 22, nameTooLong = 63, notSupp = 10004, serverFault = 10006
    }

    private func runMount(_ call: RPCCall, peer: String, trust: Trust?) async -> [UInt8] {
        var args = call.arguments
        var out = XDRWriter()
        do {
            switch NFSProgram.MountProcedure(rawValue: call.procedure) {
            case .null, nil:
                break
            case .mnt:
                let raw = try args.opaque(maxLength: 8192)
                guard raw.count <= NFSLimits.maxPath else {
                    out.uint32(MountStatus.nameTooLong.rawValue)
                    break
                }
                guard let path = String(utf8Bytes: raw), isMountPath(path) else {
                    out.uint32(MountStatus.noent.rawValue)
                    break
                }
                do {
                    let handle = try await export.rootHandle()
                    _ = mounts.withLock { $0[peer, default: []].insert("/") }
                    trust?.set()
                    out.uint32(MountStatus.ok.rawValue)
                    out.fileHandle(handle)
                    out.uint32(2)  // auth_flavors: AUTH_SYS, then AUTH_NONE
                    out.uint32(RPC.authSys)
                    out.uint32(RPC.authNone)
                } catch let status as NFSStat {
                    out.uint32((status == .notdir ? MountStatus.notDir : status == .noent ? MountStatus.noent : MountStatus.io).rawValue)
                } catch {
                    out.uint32(MountStatus.io.rawValue)
                }
            case .dump:
                for (client, paths) in mounts.withLock({ $0 }).sorted(by: { $0.key < $1.key }) {
                    for path in paths.sorted() {
                        out.bool(true)
                        out.string(client)
                        out.string(path)
                    }
                }
                out.bool(false)
            case .umnt:
                let raw = try args.opaque(maxLength: 8192)
                if let path = String(utf8Bytes: raw), Self.isRoot(path) || isMountPath(path) {
                    _ = mounts.withLock { $0[peer]?.remove("/") }
                }
            case .umntall:
                mounts.withLock { $0[peer] = nil }
            case .export:
                // The mount path is a secret: only an open export (a validation harness) tells its name.
                if Self.isRoot(mountPath) {
                    out.bool(true)
                    out.string("/")
                    out.bool(false)  // no group list: every host
                }
                out.bool(false)  // no more exports
            }
        } catch {
            counters.error()
            return RPC.accepted(xid: call.xid, stat: .garbageArgs)
        }
        return RPC.accepted(xid: call.xid, stat: .success, body: out.bytes)
    }

    private static func isRoot(_ path: String) -> Bool {
        !path.isEmpty && path.allSatisfy { $0 == "/" }
    }

    /// Whether `path` names the export: any path of slashes for an open one, else the mount path, or the mount path and the name of the
    /// volume (extra slashes around and between them are the client's own). The secret is compared in constant time; the name is not a
    /// secret, and two spellings of the same name (the client may send accents composed or decomposed) are the same.
    private func isMountPath(_ path: String) -> Bool {
        if Self.isRoot(mountPath) { return Self.isRoot(path) }
        let wanted = Array(mountPath.utf8.filter { $0 != UInt8(ascii: "/") })
        let given = Array(path.utf8)
        guard given.first == UInt8(ascii: "/") else { return false }
        let parts = given.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
        guard let secret = parts.first, parts.count <= 2, secret.count == wanted.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(secret, wanted) { difference |= a ^ b }
        guard difference == 0 else { return false }
        if parts.count == 1 { return true }
        guard let volumeName, let name = String(utf8Bytes: Array(parts[1])) else { return false }
        return name == volumeName
    }
}
