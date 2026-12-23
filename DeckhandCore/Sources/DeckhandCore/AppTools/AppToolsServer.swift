import Foundation
import Network

/// An app that is connected, and the tools it offers.
public struct AppToolsApp: Equatable, Sendable {
    public var id: String
    public var name: String
    public var platform: String
    /// What the app runs on: its framework (`nativescript`) when it says one, else its runtime.
    public var runtime: String?
    /// The iOS simulator the app says it runs on.
    public var udid: String?
    /// The Android emulator the app runs on, found from the process of its connection (an app that dials `10.0.2.2`): its AVD, which is
    /// the id of the device in Deckhand, and its serial when the emulator's command line says its port.
    public var avd: String?
    public var serial: String?
    /// The Deckhand device whose own port the app came in by (an Android device with its `adb reverse`), when it did.
    public var boundDeviceId: String?
    public var tools: [AppToolInfo]
    public var connectedAt: Date
}

/// A thing an app announced with an `event` message.
public struct AppToolsEvent: Equatable, Sendable {
    public var date: Date
    public var appId: String
    public var appName: String
    public var appRuntime: String?
    public var name: String
    public var data: JSONValue?
}

public struct AppToolsCallResult: Equatable, Sendable {
    public var value: JSONValue?
    public var milliseconds: Double?
    /// Errors the app logged since its previous answer.
    public var logs: [JSONValue]
}

public enum AppToolsError: Error, Equatable, Sendable, CustomStringConvertible {
    case notConnected(String)
    case disconnected
    case timeout(String)
    /// The tool ran and said no.
    case failed(String)
    /// The same, with the errors the app logged since its previous answer.
    case failedWithLogs(String, [JSONValue])

    public var description: String {
        switch self {
        case .notConnected(let id): "No app “\(id)” is connected"
        case .disconnected: "The app disconnected before it answered"
        case .timeout(let tool): "“\(tool)” did not answer in time"
        case .failed(let message), .failedWithLogs(let message, _): message
        }
    }
}

/// The daemon side of the app ↔ daemon protocol (see docs/app-tools-protocol.md): apps connect out to it over a WebSocket, say
/// which tools they have, and answer the calls it sends. One listener for all (the simulators and anything that reaches this Mac),
/// and a listener of its own for each Android device, whose `adb reverse` says which device an app is on.
///
/// Without a token only this Mac's own processes can connect (the listener is on the loopback interface, and a browser page of
/// another origin is refused); with one, any host that knows it.
public final class AppToolsServer: @unchecked Sendable {
    private final class Peer: @unchecked Sendable {
        let id = UUID()
        let connection: NWConnection
        let boundDeviceId: String?
        var hello: AppToolsHello?
        var tools: [AppToolInfo] = []
        var connectedAt = Date()
        var lastPong = Date()
        /// Set while this app is asked to prove it is alive: a `toolsChanged` clears it.
        var awaitingTools = false
        var answeredTools = false
        var closed = false
        /// The device of an app that did not say, found from its socket.
        var resolved: AppToolsPeerDevice?

        init(connection: NWConnection, boundDeviceId: String?) {
            self.connection = connection
            self.boundDeviceId = boundDeviceId
        }
    }

    private final class Pending: @unchecked Sendable {
        let peer: UUID
        let tool: String
        let continuation: CheckedContinuation<AppToolsCallResult, Error>
        init(peer: UUID, tool: String, continuation: CheckedContinuation<AppToolsCallResult, Error>) {
            self.peer = peer
            self.tool = tool
            self.continuation = continuation
        }
    }

    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "[::1]", "::1", "10.0.2.2", "10.0.3.2"]
    static let maxWaitingForHello = 16
    static let maxEvents = 200

    private let queue = DispatchQueue(label: "deckhand.apptools")
    private var listeners: [String: NWListener] = [:]
    private var peers: [UUID: Peer] = [:]
    private var pending: [String: Pending] = [:]
    private var recentEvents: [AppToolsEvent] = []
    private var tokenValue: String?
    private var pingTimer: DispatchSourceTimer?
    private let helloTimeout: TimeInterval
    private let pingInterval: TimeInterval
    private let replacementWait: TimeInterval
    /// Called, off the main thread and off the server queue, when an app connects, goes or changes its tools.
    public var onChange: (@Sendable () -> Void)?
    private let notifyQueue = DispatchQueue(label: "deckhand.apptools.notify")

    private let peerResolver: (any AppToolsPeerResolving)?

    /// With a `peerResolver`, an iOS app that does not send its simulator (`udid`) is looked up by its connection.
    public init(token: String? = nil, helloTimeout: TimeInterval = 10, pingInterval: TimeInterval = 5, replacementWait: TimeInterval = 2,
                peerResolver: (any AppToolsPeerResolving)? = nil) {
        self.peerResolver = peerResolver
        tokenValue = (token?.isEmpty ?? true) ? nil : token
        self.helloTimeout = helloTimeout
        self.pingInterval = pingInterval
        self.replacementWait = replacementWait
    }

    /// The token an app has to say. Listeners that are already open keep their reach: restart them to change who can connect.
    public var token: String? {
        get { queue.sync { tokenValue } }
        set { queue.sync { tokenValue = (newValue?.isEmpty ?? true) ? nil : newValue } }
    }

    // MARK: Listening

    /// Starts listening on `port` (0: any free port) and says which one it got. With `boundDeviceId`, apps that come in by this
    /// listener are on that device. Listening again for the same device replaces the first listener.
    @discardableResult
    public func listen(port: UInt16 = 0, boundDeviceId: String? = nil) async throws -> UInt16 {
        let key = boundDeviceId ?? ""
        let listener = try makeListener(port: port, boundDeviceId: boundDeviceId)
        let old: NWListener? = queue.sync {
            let previous = listeners[key]
            listeners[key] = listener
            return previous
        }
        old?.cancel()
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.first() { continuation.resume(returning: listener.port?.rawValue ?? port) }
                case .failed(let error):
                    if once.first() { continuation.resume(throwing: error) }
                case .cancelled:
                    if once.first() { continuation.resume(throwing: AppToolsError.disconnected) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func isListening(boundDeviceId: String? = nil) -> Bool {
        queue.sync { listeners[boundDeviceId ?? ""] != nil }
    }

    public func stopListening(boundDeviceId: String? = nil) {
        let key = boundDeviceId ?? ""
        let listener = queue.sync { listeners.removeValue(forKey: key) }
        listener?.cancel()
        queue.async { [self] in
            for peer in peers.values where peer.boundDeviceId == boundDeviceId { drop(peer, reason: nil) }
        }
    }

    /// Closes every listener and every connection.
    public func stop() {
        let all = queue.sync { () -> [NWListener] in
            let all = Array(listeners.values)
            listeners = [:]
            return all
        }
        for listener in all { listener.cancel() }
        queue.async { [self] in
            for peer in Array(peers.values) { drop(peer, reason: nil) }
            pingTimer?.cancel()
            pingTimer = nil
        }
    }

    private func makeListener(port: UInt16, boundDeviceId: String?) throws -> NWListener {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = AppToolsCodec.maxFrameBytes
        options.setClientRequestHandler(queue) { [weak self] _, headers in
            let origin = headers.first { $0.name.lowercased() == "origin" }?.value
            let allowed = self?.allows(origin: origin) ?? false
            return NWProtocolWebSocket.Response(status: allowed ? .accept : .reject, subprotocol: nil)
        }
        // a call and its answer are short messages that wait for each other: no waiting to batch them
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        // with no token, nothing from the network reaches the listener
        if token == nil { parameters.requiredInterfaceType = .loopback }
        let listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port) ?? .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, boundDeviceId: boundDeviceId)
        }
        return listener
    }

    /// Without a token, a page of another origin may not connect: a browser lets any page open a WebSocket to this Mac.
    private func allows(origin: String?) -> Bool {
        guard tokenValue == nil, let origin, !origin.isEmpty else { return true }
        guard let host = URL(string: origin)?.host else { return false }
        return Self.loopbackHosts.contains(host) || Self.loopbackHosts.contains("[\(host)]")
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection, boundDeviceId: String?) {
        let waiting = peers.values.filter { $0.hello == nil }.count
        guard waiting < Self.maxWaitingForHello else {
            connection.cancel()
            return
        }
        let peer = Peer(connection: connection, boundDeviceId: boundDeviceId)
        peers[peer.id] = peer
        connection.stateUpdateHandler = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .failed, .cancelled: self.drop(peer, reason: nil)
            default: break
            }
        }
        connection.start(queue: queue)
        receive(from: peer)
        queue.asyncAfter(deadline: .now() + helloTimeout) { [weak self, weak peer] in
            guard let self, let peer, peer.hello == nil else { return }
            self.drop(peer, reason: nil)
        }
        startPingTimer()
    }

    private func receive(from peer: Peer) {
        peer.connection.receiveMessage { [weak self, weak peer] data, context, _, error in
            guard let self, let peer, !peer.closed else { return }
            if error != nil {
                self.drop(peer, reason: nil)
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .close:
                self.drop(peer, reason: nil)
                return
            case .pong:
                peer.lastPong = Date()
            case .text:
                if let data { self.handle(data, from: peer) }
            default:
                break
            }
            self.receive(from: peer)
        }
    }

    private func handle(_ data: Data, from peer: Peer) {
        peer.lastPong = Date()
        let message: AppToolsIncoming
        do {
            message = try AppToolsCodec.decode(data)
        } catch let error as AppToolsFrameError {
            // a connected app that sends rubbish is ignored; one that has not said hello is refused
            if peer.hello == nil { refuse(peer, error.code, error.message) }
            return
        } catch {
            return
        }
        guard let hello = peer.hello else {
            if case .hello(let hello) = message { accept(hello, from: peer) } else { refuse(peer, .badMessage, "The first message has to be hello") }
            return
        }
        switch message {
        case .hello, .unknown:
            break
        case .toolsChanged(let tools):
            peer.tools = tools
            peer.answeredTools = true
            changed()
        case .result(let result):
            complete(result, from: peer)
        case .event(let name, let data):
            recentEvents.append(AppToolsEvent(date: Date(), appId: hello.deviceId, appName: hello.name, appRuntime: hello.runtimeLabel, name: name, data: data))
            if recentEvents.count > Self.maxEvents { recentEvents.removeFirst(recentEvents.count - Self.maxEvents) }
        }
    }

    private func accept(_ hello: AppToolsHello, from peer: Peer) {
        if let wanted = tokenValue, hello.token != wanted {
            // a wrong token waits, so guessing one is slow
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self, weak peer] in
                guard let self, let peer else { return }
                self.refuse(peer, .unauthorized, "The token is not the one Deckhand has")
            }
            return
        }
        let others = peers.values.filter { $0 !== peer && $0.hello != nil && !$0.closed }
        if let same = others.first(where: { $0.hello?.deviceId == hello.deviceId }) {
            // the same app twice: the one that is there stays if it still answers
            ask(same) { [weak self, weak peer] answers in
                guard let self, let peer, !peer.closed else { return }
                if answers {
                    self.refuse(peer, .duplicate, "An app with this deviceId is connected already")
                } else {
                    self.drop(same, reason: nil)
                    self.admit(hello, peer)
                }
            }
            return
        }
        admit(hello, peer)
        // the same app after a reload, or another device running it: the older one stays only if it answers
        for older in others where older.hello?.pin == hello.pin {
            ask(older) { [weak self] answers in if !answers { self?.drop(older, reason: nil) } }
        }
    }

    /// Tells `onChange` from a queue of its own, so it can ask `apps()`.
    private func changed() {
        let handler = onChange
        notifyQueue.async { handler?() }
    }

    private func admit(_ hello: AppToolsHello, _ peer: Peer) {
        peer.hello = hello
        peer.tools = hello.tools
        peer.connectedAt = Date()
        send(AppToolsCodec.welcome(), to: peer)
        changed()
        resolveDevice(of: peer, hello)
    }

    /// An app that names no device and came in by the main listener (an iOS simulator, or an Android emulator that dials `10.0.2.2`):
    /// the device is that of the process on the other end.
    private func resolveDevice(of peer: Peer, _ hello: AppToolsHello) {
        guard let peerResolver, hello.udid == nil, hello.platform == "ios" || hello.platform == "android", peer.boundDeviceId == nil,
              case .hostPort(_, let port) = peer.connection.endpoint else { return }
        Task { [weak self, weak peer] in
            guard let device = await peerResolver.device(forRemotePort: port.rawValue), let self else { return }
            self.queue.async {
                guard let peer, !peer.closed else { return }
                peer.resolved = device
                self.changed()
            }
        }
    }

    /// Asks an app for its tools, and says whether it answered within the wait.
    private func ask(_ peer: Peer, completion: @escaping @Sendable (Bool) -> Void) {
        peer.answeredTools = false
        send(AppToolsCodec.listTools(), to: peer)
        queue.asyncAfter(deadline: .now() + replacementWait) { [weak peer] in completion(peer?.answeredTools ?? false) }
    }

    private func refuse(_ peer: Peer, _ code: AppToolsErrorCode, _ message: String) {
        send(AppToolsCodec.error(code, message), to: peer)
        close(peer, code: .protocolCode(.policyViolation))
    }

    private func drop(_ peer: Peer, reason: AppToolsError?) {
        guard !peer.closed else { return }
        peer.closed = true
        peers[peer.id] = nil
        peer.connection.cancel()
        let failed = pending.filter { $0.value.peer == peer.id }
        for (id, call) in failed {
            pending[id] = nil
            call.continuation.resume(throwing: reason ?? AppToolsError.disconnected)
        }
        if peer.hello != nil { changed() }
    }

    // MARK: Sending

    private func send(_ data: Data, to peer: Peer) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        peer.connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func close(_ peer: Peer, code: NWProtocolWebSocket.CloseCode) {
        guard !peer.closed else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = code
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        peer.connection.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.queue.async { self.drop(peer, reason: nil) }
        })
    }

    // MARK: Pings

    private func startPingTimer() {
        guard pingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        timer.setEventHandler { [weak self] in self?.pingAll() }
        timer.resume()
        pingTimer = timer
    }

    private func pingAll() {
        let now = Date()
        for peer in Array(peers.values) {
            // two pings with no answer: the app is gone
            if now.timeIntervalSince(peer.lastPong) > pingInterval * 3 {
                drop(peer, reason: nil)
                continue
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            metadata.setPongHandler(queue) { [weak peer] _ in peer?.lastPong = Date() }
            let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
            peer.connection.send(content: Data(), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
    }

    // MARK: What is connected

    /// The apps that are connected now.
    public func apps() -> [AppToolsApp] {
        queue.sync {
            peers.values.compactMap { peer in
                guard let hello = peer.hello, !peer.closed else { return nil }
                return AppToolsApp(id: hello.deviceId, name: hello.name, platform: hello.platform, runtime: hello.runtimeLabel,
                                   udid: hello.udid ?? peer.resolved?.udid, avd: peer.resolved?.avd, serial: peer.resolved?.serial,
                                   boundDeviceId: peer.boundDeviceId, tools: peer.tools, connectedAt: peer.connectedAt)
            }
            .sorted { $0.connectedAt < $1.connectedAt }
        }
    }

    /// What apps announced, oldest first.
    public func events(limit: Int = 50) -> [AppToolsEvent] {
        queue.sync { Array(recentEvents.suffix(max(1, limit))) }
    }

    // MARK: Calling

    /// Calls a tool of an app and waits for its one answer.
    public func call(appId: String, tool: String, args: [JSONValue] = [], timeout: Duration = .seconds(30)) async throws -> AppToolsCallResult {
        let callId = String(Self.callCounter.next())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppToolsCallResult, Error>) in
                queue.async { [self] in
                    guard let peer = peers.values.first(where: { $0.hello?.deviceId == appId && !$0.closed }) else {
                        continuation.resume(throwing: AppToolsError.notConnected(appId))
                        return
                    }
                    pending[callId] = Pending(peer: peer.id, tool: tool, continuation: continuation)
                    send(AppToolsCodec.call(id: callId, tool: tool, args: args), to: peer)
                    queue.asyncAfter(deadline: .now() + timeout.appToolsSeconds) { [self] in
                        guard let call = pending.removeValue(forKey: callId) else { return }
                        call.continuation.resume(throwing: AppToolsError.timeout(tool))
                    }
                }
            }
        } onCancel: {
            queue.async { [self] in
                guard let call = pending.removeValue(forKey: callId) else { return }
                call.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func complete(_ result: AppToolsResult, from peer: Peer) {
        // an answer that belongs to a call of another app, or to none, is not trusted
        guard let call = pending[result.id], call.peer == peer.id else { return }
        pending[result.id] = nil
        if result.ok {
            call.continuation.resume(returning: AppToolsCallResult(value: result.value, milliseconds: result.milliseconds, logs: result.logs))
        } else {
            let message = result.error ?? "The tool failed"
            call.continuation.resume(throwing: result.logs.isEmpty ? AppToolsError.failed(message) : AppToolsError.failedWithLogs(message, result.logs))
        }
    }
}

/// The ids of calls: unique for this run of Deckhand, which is all a connection needs, and cheaper than a UUID.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

extension AppToolsServer {
    fileprivate static let callCounter = Counter()
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

extension Duration {
    var appToolsSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
