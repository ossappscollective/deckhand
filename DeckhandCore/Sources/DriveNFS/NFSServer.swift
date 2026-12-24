import Darwin
import DriveKit
import Foundation
import Synchronization

public enum NFSServerError: LocalizedError, Equatable, Sendable {
    case socket(String)

    public var errorDescription: String? {
        switch self {
        case .socket(let reason): "The NFS server could not start: \(reason)"
        }
    }
}

/// A user-space NFS v3 server for one `NFSExport`, on a port of the loopback address that the system picks.
///
/// Plain Darwin sockets with one blocking reader and one blocking writer thread per connection, rather than Network.framework:
/// the bind to 127.0.0.1 is explicit and cannot widen, port 0 gives the real port back, and a reader that stops reading is all
/// it takes to push back on a client (at most `maxRequestsInFlight` calls per connection are worked on, so memory is bounded by
/// that and the record size, whatever the client sends). A handful of connections is all a mount makes, so threads cost nothing.
/// Calls run as tasks and their replies leave in the order they complete, matched by xid.
public actor NFSServer {
    /// The largest RPC record accepted: a WRITE of `maxTransferSize` and its headers.
    static let recordSlack = 64 * 1024

    private let export: NFSExport
    private let log: (@Sendable (String) -> Void)?
    private let maxConnections: Int
    private let maxRequestsInFlight: Int
    private let unauthenticatedTimeout: Duration
    private let bindAddress: String
    private let bindPort: UInt16
    private let counters = ServerCounters()
    private let router: NFSRouter
    private var core: ServerCore?

    public private(set) var port: UInt16?

    /// The path the mount protocol answers to: `/` and 32 random hex digits, made for this server. The server has no authentication
    /// (a client of the loopback address is whoever connects), so a process that scans the ports and sends `MNT /` gets nothing:
    /// only the path of the mount (`NFSMount.mount` knows it from `port`) leads to the root handle. `/` stands for an open export,
    /// which only a validation harness (`testOnlyBindAddress`) gets.
    public nonisolated let mountPath: String

    /// The name of the volume, as the last component of the path to mount (`displayName` cleaned: `NFSMountPaths.sanitizedName`), or
    /// `nil` for a server that was given none (and for an open export, which any path mounts). Finder and the mount table show a
    /// network volume under that name.
    public nonisolated let volumeName: String?

    /// What `NFSMount` mounts: `mountPath`, then `/` and `volumeName` when there is one. The name is not a secret and the server checks
    /// it too (a client that knows the secret and spells the name differently is refused), but it is the secret part that matters.
    public nonisolated var volumePath: String { volumeName.map { NFSMountPaths.volumePath(token: mountPath, name: $0) } ?? mountPath }

    /// `testOnlyBindAddress` and `testOnlyBindPort` exist so that a validation harness can serve a client that is not on this Mac (a
    /// Linux container, to check the protocol with an NFS client other than the kernel's own) and start again on the same port. The
    /// address must be the dotted address of one local interface, never `0.0.0.0`. Production code passes neither: the server then
    /// listens on 127.0.0.1 and a port the system picks. With a `testOnlyBindAddress` the mount path is `/` (any client mounts), unless
    /// `mountPath` is given. `displayName` is what the volume is called in Finder (the device's name): it ends the path that is mounted,
    /// which then is `/<secret>/<name>` (the secret alone is answered too).
    public init(
        export: NFSExport, maxConnections: Int = 16, maxRequestsInFlight: Int = 32, testOnlyBindAddress: String? = nil,
        testOnlyBindPort: UInt16 = 0, mountPath: String? = nil, displayName: String? = nil, unauthenticatedTimeout: Duration = .seconds(30),
        log: (@Sendable (String) -> Void)? = nil
    ) {
        self.export = export
        self.bindAddress = testOnlyBindAddress ?? "127.0.0.1"
        self.bindPort = testOnlyBindPort
        self.log = log
        self.maxConnections = max(1, maxConnections)
        self.maxRequestsInFlight = max(1, maxRequestsInFlight)
        self.unauthenticatedTimeout = unauthenticatedTimeout
        let path = mountPath ?? (testOnlyBindAddress == nil ? NFSMountPaths.makeToken() : "/")
        self.mountPath = path
        let name = path.allSatisfy { $0 == "/" } ? nil : displayName.map(NFSMountPaths.sanitizedName)
        self.volumeName = name
        self.router = NFSRouter(export: export, counters: counters, mountPath: path, volumeName: name)
    }

    /// Starts listening on 127.0.0.1 (see `init`) and returns the port (NFS and MOUNT both answer on it).
    public func start() async throws -> UInt16 {
        if let port { return port }
        await export.begin()
        await export.setLog(log)
        let recordLimit = export.options.maxTransferSize + Self.recordSlack
        let core = try ServerCore(
            router: router, counters: counters, bindAddress: bindAddress, bindPort: bindPort,
            maxConnections: maxConnections, maxRequestsInFlight: maxRequestsInFlight, maxRecordSize: recordLimit,
            unauthenticatedTimeout: unauthenticatedTimeout, log: log)
        self.core = core
        port = core.port
        NFSMountPaths.register(volumePath, port: core.port)
        log?("NFS server listening on \(bindAddress):\(core.port)")
        return core.port
    }

    /// Stops listening, closes the connections, waits for the calls being worked on, and uploads everything that is pending.
    ///
    /// Unmount the volume first (`NFSMount.unmount`): the kernel's NFS client has crashed the Mac when its server went away while it
    /// was writing to the mount.
    public func stop() async {
        guard let core else { return }
        self.core = nil
        if let port { NFSMountPaths.unregister(port: port, path: volumePath) }
        port = nil
        await core.shutdown()
        do {
            try await export.shutdown()
        } catch {
            log?("pending data could not be uploaded when the server stopped: \(error.localizedDescription)")
        }
        log?("NFS server stopped")
    }

    /// Uploads every file with pending writes now. Throws the first error.
    public func flushAll() async throws {
        try await export.flushAll()
    }

    public nonisolated var stats: NFSServerStats {
        counters.snapshot(pendingWrites: export.pendingWrites.withLock { $0 })
    }

    /// Hosts (by address) the mount protocol has recorded a mount for.
    public nonisolated var mountedClients: [String: Set<String>] { router.mountedClients }
}

/// The sockets and threads of a running server.
final class ServerCore: Sendable {
    let port: UInt16
    private let listener: Int32
    private let wakeRead: Int32
    private let wakeWrite: Int32
    private let router: NFSRouter
    private let counters: ServerCounters
    private let maxConnections: Int
    private let maxRequestsInFlight: Int
    private let maxRecordSize: Int
    /// How long a connection that has not shown that it is the client of the mount (see `Trust`) may stay.
    private let unauthenticatedTimeout: Duration
    /// What every connection together may hold of records being worked on (the cap per connection is `maxRequestsInFlight` records).
    private let maxRecordBytes: Int
    private let recordBytes = Mutex(0)
    private let log: (@Sendable (String) -> Void)?
    private let threads = DispatchGroup()
    private let inFlight = Mutex(0)

    private struct State {
        var stopping = false
        var connections: [Int: Connection] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    init(
        router: NFSRouter, counters: ServerCounters, bindAddress: String, bindPort: UInt16, maxConnections: Int,
        maxRequestsInFlight: Int, maxRecordSize: Int, unauthenticatedTimeout: Duration = .seconds(30),
        log: (@Sendable (String) -> Void)?
    ) throws {
        self.router = router
        self.counters = counters
        self.maxConnections = maxConnections
        self.maxRequestsInFlight = maxRequestsInFlight
        self.maxRecordSize = maxRecordSize
        self.unauthenticatedTimeout = unauthenticatedTimeout
        self.maxRecordBytes = max(64 << 20, maxRecordSize * 4)
        self.log = log

        var local = in_addr()
        guard bindAddress != "0.0.0.0", inet_pton(AF_INET, bindAddress, &local) == 1 else {
            throw NFSServerError.socket("\(bindAddress) is not the address of one interface")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NFSServerError.socket("socket: \(String(cString: strerror(errno)))") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = bindPort.bigEndian
        address.sin_addr = local
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw NFSServerError.socket("bind or listen on \(bindAddress): \(reason)")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            Darwin.close(fd)
            throw NFSServerError.socket("pipe: \(String(cString: strerror(errno)))")
        }
        self.listener = fd
        self.wakeRead = pipeFDs[0]
        self.wakeWrite = pipeFDs[1]
        self.port = UInt16(bigEndian: actual.sin_port)
        threads.enter()
        let thread = Thread { [self] in
            acceptLoop()
            threads.leave()
        }
        thread.name = "deckhand-nfs-accept"
        thread.start()
    }

    private func acceptLoop() {
        while true {
            var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, 2000)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if fds[1].revents != 0 || state.withLock({ $0.stopping }) { break }
            closeUnauthenticated()
            guard ready > 0, fds[0].revents & Int16(POLLIN) != 0 else { continue }
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            accepted(client)
        }
    }

    private func accepted(_ fd: Int32) {
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var evicted: Connection?
        let connection: Connection? = state.withLock { state in
            guard !state.stopping else { return nil }
            if state.connections.count >= maxConnections {
                // The client of the mount is never turned away by processes that only hold connections open: the oldest connection that
                // has not shown that it is the client (a call that names the mount path or a handle) makes room.
                guard let victim = state.connections.values.filter({ !$0.trust.isSet }).min(by: { $0.id < $1.id }) else { return nil }
                state.connections[victim.id] = nil
                evicted = victim
            }
            state.nextID += 1
            let connection = Connection(id: state.nextID, fd: fd, maxInFlight: maxRequestsInFlight)
            state.connections[connection.id] = connection
            return connection
        }
        if let evicted {
            log?("connection \(evicted.id) closed: no call that names the mount, and the server is full")
            evicted.close()
        }
        guard let connection else {
            log?("connection refused: too many or stopping")
            Darwin.close(fd)
            return
        }
        counters.connection(1)
        threads.enter()
        threads.enter()
        let reader = Thread { [self] in
            readLoop(connection)
            finished(connection)
            threads.leave()
        }
        let writer = Thread { [self] in
            connection.writeLoop(counters: counters)
            finished(connection)
            threads.leave()
        }
        reader.name = "deckhand-nfs-read-\(connection.id)"
        writer.name = "deckhand-nfs-write-\(connection.id)"
        reader.start()
        writer.start()
    }

    /// Closes the connections that have been open for `unauthenticatedTimeout` without a call that names the mount (a process that
    /// connects and says nothing). A connection with a call being worked on stays.
    private func closeUnauthenticated() {
        let limit = unauthenticatedTimeout
        let now = ContinuousClock.now
        let stale: [Connection] = state.withLock { state in
            state.connections.values.filter { !$0.trust.isSet && !$0.hasCallsInFlight && now - $0.opened >= limit }
        }
        for connection in stale {
            log?("connection \(connection.id) closed: nothing that names the mount in \(limit)")
            connection.close()
        }
    }

    /// Waits until `count` bytes more of records may be held; `false` when the connection ended meanwhile.
    private func reserveRecordBytes(_ count: Int, on connection: Connection) -> Bool {
        while !connection.isClosed {
            let granted = recordBytes.withLock { total -> Bool in
                guard total + count <= maxRecordBytes || total == 0 else { return false }
                total += count
                return true
            }
            if granted { return true }
            usleep(2000)
        }
        return false
    }

    /// The last of its two threads to end closes the socket.
    private func finished(_ connection: Connection) {
        if connection.threadEnded() {
            state.withLock { $0.connections[connection.id] = nil }
            counters.connection(-1)
        }
    }

    private func readLoop(_ connection: Connection) {
        var assembler = RecordAssembler(maxRecordSize: maxRecordSize)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        defer { connection.close() }
        while !connection.isClosed {
            let n = buffer.withUnsafeMutableBytes { read(connection.fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 { return }
            counters.received(n)
            let records: [[UInt8]]
            do {
                records = try buffer.withUnsafeBytes { try assembler.append(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            } catch {
                counters.error()
                log?("connection \(connection.id) dropped: \(error)")
                return
            }
            for record in records {
                guard connection.acquireSlot() else { return }
                guard reserveRecordBytes(record.count, on: connection) else {
                    connection.giveSlotBack()
                    return
                }
                dispatch(record, on: connection)
            }
        }
    }

    private func dispatch(_ record: [UInt8], on connection: Connection) {
        inFlight.withLock { $0 += 1 }
        let size = record.count
        Task {
            let reply = await router.process(record, peer: "127.0.0.1", trust: connection.trust)
            connection.send(reply)
            recordBytes.withLock { $0 -= size }
            inFlight.withLock { $0 -= 1 }
        }
    }

    /// Closes everything and waits (a few seconds at most) for the threads and the calls in flight.
    func shutdown() async {
        let connections: [Connection] = state.withLock { state in
            state.stopping = true
            return Array(state.connections.values)
        }
        var byte: UInt8 = 1
        _ = write(wakeWrite, &byte, 1)
        for connection in connections { connection.close() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async { [threads] in
                _ = threads.wait(timeout: .now() + 5)
                continuation.resume()
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while inFlight.withLock({ $0 }) > 0, .now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        Darwin.close(listener)
        Darwin.close(wakeRead)
        Darwin.close(wakeWrite)
    }
}

/// One client socket. Replies are queued here and written by the connection's writer thread; a call holds a slot from the moment it is
/// read until its reply is written, which is what bounds the memory a client can make the server hold.
final class Connection: Sendable {
    let id: Int
    let fd: Int32
    let opened = ContinuousClock.now
    /// Set once a call shows that this is a client of the mount.
    let trust = Trust()
    private let slots: DispatchSemaphore
    private let output = DispatchSemaphore(value: 0)

    private struct State {
        var closed = false
        var queue: [[UInt8]?] = []
        var threadsAlive = 2
        /// Slots taken and not given back yet.
        var slotsHeld = 0
    }

    private let state = Mutex(State())

    init(id: Int, fd: Int32, maxInFlight: Int) {
        self.id = id
        self.fd = fd
        self.slots = DispatchSemaphore(value: maxInFlight)
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    var hasCallsInFlight: Bool { state.withLock { $0.slotsHeld > 0 } }

    /// A slot taken by `acquireSlot` for a call that will not be made.
    func giveSlotBack() { releaseSlot() }

    /// A semaphore must be back at its first value when it is freed, or libdispatch stops the process: what a connection that ends
    /// with calls in flight (a client gone before their replies) still holds is given back here.
    deinit {
        let held = state.withLock { $0.slotsHeld }
        for _ in 0..<held { slots.signal() }
    }

    /// Waits for room for one more call in flight; `false` when the connection closed meanwhile.
    func acquireSlot() -> Bool {
        while !isClosed {
            if slots.wait(timeout: .now() + .milliseconds(200)) == .success {
                state.withLock { $0.slotsHeld += 1 }
                return true
            }
        }
        return false
    }

    private func releaseSlot() {
        state.withLock { $0.slotsHeld -= 1 }
        slots.signal()
    }

    /// Queues a reply (`nil` for a call that has none) and gives the slot of the call back once it is written.
    func send(_ reply: [UInt8]?) {
        let queued: Bool = state.withLock { state in
            guard !state.closed else { return false }
            state.queue.append(reply.map { RecordAssembler.frame($0) })
            return true
        }
        if queued {
            output.signal()
        } else {
            releaseSlot()
        }
    }

    func close() {
        let first: Bool = state.withLock { state in
            let first = !state.closed
            state.closed = true
            return first
        }
        if first { shutdown(fd, SHUT_RDWR) }
        output.signal()
    }

    func writeLoop(counters: ServerCounters) {
        defer { close() }
        while true {
            output.wait()
            let (closed, next): (Bool, [UInt8]??) = state.withLock { state in
                (state.closed, state.queue.isEmpty ? nil : state.queue.removeFirst())
            }
            if closed { return }
            guard let item = next else { continue }
            if let bytes = item {
                if !writeAll(bytes) { return }
                counters.sent(bytes.count)
            }
            releaseSlot()
        }
    }

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + done, bytes.count - done) }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            done += n
        }
        return true
    }

    /// `true` for the thread that ends last, which closes the descriptor.
    func threadEnded() -> Bool {
        let last: Bool = state.withLock { state in
            state.threadsAlive -= 1
            return state.threadsAlive == 0
        }
        if last { Darwin.close(fd) }
        return last
    }
}
