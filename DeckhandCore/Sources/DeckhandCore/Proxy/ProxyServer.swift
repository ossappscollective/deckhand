import Darwin
import Foundation
import Security

public struct ProxyOptions: Sendable {
    /// 0 lets the system pick a free port.
    public var port = 8899
    /// Also accept phones and tablets on the local network, not just this Mac. They are inspected like simulators.
    public var allowsNetworkClients = false
    /// Decrypt HTTPS (with the Deckhand certificate). When false every CONNECT is tunnelled untouched.
    public var interceptHTTPS = true
    /// Hosts that are tunnelled untouched even when interception is on: `example.com`, `*.example.com` and `*-pa.example.com`.
    /// Apple's system services pin their certificates, so decrypting them only produces failures.
    public var bypassHosts: [String] = ProxyOptions.defaultBypassHosts
    /// Which clients are inspected. The rest are forwarded without being decrypted or shown: with the macOS proxy
    /// on, every app on the Mac passes through, and most of them do not trust Deckhand's certificate.
    public var inspects: @Sendable (ClientInfo) -> Bool = { _ in true }
    /// Check the certificates of the real servers. Turn off for servers with a private CA.
    public var verifyUpstream = true
    /// Largest body kept for display, per request and per response.
    public var bodyLimit = 10 * 1024 * 1024
    /// Replaces the system trust store when checking servers (used by tests).
    public var upstreamAnchors: [SecCertificate]?
    public var maxConnections = 400
    /// What to answer, block or delay: asked about every request of an inspected client.
    public var rules: NetworkRuleSet?
    /// Where the hosts that rejected the certificate are kept, so an app that pins its certificates fails once for
    /// each host and not once per run. nil keeps them in memory only.
    public var learnedHostsPath: String?

    public init() {}

    /// Apple's services and the private APIs of Google Play services and Firebase pin their certificates, so
    /// decrypting them only makes the first connection of each fail.
    public static let defaultBypassHosts = ["*.apple.com", "*.icloud.com", "*.mzstatic.com", "*.cdn-apple.com",
                                            "*.apple-dns.net", "*.push.apple.com", "apple.com", "icloud.com",
                                            "*-pa.googleapis.com", "android.apis.google.com", "app-measurement.com",
                                            "*.app-measurement.com", "*.crashlytics.com",
                                            "firebaseinstallations.googleapis.com"]

    /// Simulators, and Android devices and emulators reached through adb.
    public static let inspectsMobile: @Sendable (ClientInfo) -> Bool = { client in
        client.deviceId != nil || client.remoteAddress != nil || client.app == "Android (adb)" || client.app == "Android emulator"
    }

    func bypasses(_ host: String) -> Bool {
        let host = host.lowercased()
        return bypassHosts.contains { pattern in
            let pattern = pattern.lowercased().trimmingCharacters(in: .whitespaces)
            if pattern.hasPrefix("*") { return host.hasSuffix(String(pattern.dropFirst(1))) }
            return host == pattern
        }
    }
}

public enum ProxyError: Error, CustomStringConvertible {
    case bind(String)

    public var description: String {
        switch self {
        case .bind(let message): message
        }
    }
}

/// An HTTP and HTTPS man-in-the-middle proxy that reports every exchange as an `HTTPFlow`.
///
/// One thread serves each client connection with blocking sockets. HTTPS is decrypted by answering CONNECT,
/// presenting a certificate for the requested host made by the `CertificateAuthority`, and speaking TLS to the
/// real server separately. Both sides are forced to HTTP/1.1.
public final class ProxyServer: @unchecked Sendable {
    public let options: ProxyOptions
    private let authority: CertificateAuthority
    private let attribution: any ClientAttributing
    private let onFlow: @Sendable (HTTPFlow) -> Void
    private let lock = NSLock()
    /// A socket that accepts clients. The main one takes whatever connects to the proxy's port; one for a device takes
    /// only what comes through that device's own port, which is how its traffic is told from every other device's.
    private struct Listener {
        let descriptor: Int32
        let port: Int
        let deviceId: String?
    }
    private var listeners: [Listener] = []
    private var nextFlowId = 1
    private var connections: [ObjectIdentifier: any ByteChannel] = [:]
    private var running = false
    fileprivate let conditionsBox = ConditionsBox()
    /// The conditions of each device that has its own; a device without one gets `conditions`.
    private var deviceConditions: [String: ConditionsBox] = [:]

    /// The port clients are pointed at.
    public var port: Int { lock.withLock { listeners.first { $0.deviceId == nil }?.port ?? 0 } }

    /// The port of the device's own listener, once `openPort(forDevice:)` has opened it.
    public func port(forDevice id: String) -> Int? {
        lock.withLock { listeners.first { $0.deviceId == id }?.port }
    }

    /// A slower or missing network for the clients being inspected that have no setting of their own; takes effect at
    /// once, also for open connections.
    public var conditions: NetworkConditions {
        get { conditionsBox.value }
        set { conditionsBox.value = newValue }
    }

    /// The conditions of one device, which do not touch the others'. Also take effect at once.
    public func conditions(forDevice id: String) -> NetworkConditions {
        box(forDevice: id).value
    }

    public func setConditions(_ new: NetworkConditions, forDevice id: String) {
        box(forDevice: id).value = new
    }

    /// A device's own box starts as what everyone has, and is made when the device first connects or is first set, so that
    /// a connection that is open when it is set sees the change.
    private func box(forDevice id: String) -> ConditionsBox {
        lock.withLock {
            if let box = deviceConditions[id] { return box }
            let box = ConditionsBox()
            box.value = conditionsBox.value
            deviceConditions[id] = box
            return box
        }
    }

    fileprivate func conditionsBox(for client: ClientInfo) -> ConditionsBox {
        client.deviceId.map(box(forDevice:)) ?? conditionsBox
    }

    public init(authority: CertificateAuthority, attribution: any ClientAttributing = LsofAttribution(),
                options: ProxyOptions = ProxyOptions(), onFlow: @escaping @Sendable (HTTPFlow) -> Void) {
        self.authority = authority
        self.attribution = attribution
        self.options = options
        self.onFlow = onFlow
        if let path = options.learnedHostsPath,
           let data = FileManager.default.contents(atPath: path),
           let hosts = try? JSONDecoder().decode([String].self, from: data) {
            passedThrough = Set(hosts)
        }
    }

    // MARK: Lifecycle

    public func start() throws {
        _ = try openListener(port: options.port, allowsNetwork: options.allowsNetworkClients, deviceId: nil)
    }

    /// Opens a port for one device and returns it. What arrives on it is that device's, whatever else is known about the
    /// connection: Android devices reach the proxy through adb, where every device looks the same. Loopback only.
    @discardableResult
    public func openPort(forDevice id: String) throws -> Int {
        if let existing = port(forDevice: id) { return existing }
        return try openListener(port: 0, allowsNetwork: false, deviceId: id)
    }

    /// Closes the port of a device. Connections that are open go on until they end.
    public func closePort(forDevice id: String) {
        let closed = lock.withLock { () -> Listener? in
            guard let index = listeners.firstIndex(where: { $0.deviceId == id }) else { return nil }
            return listeners.remove(at: index)
        }
        if let closed { close(closed) }
    }

    private func openListener(port requested: Int, allowsNetwork: Bool, deviceId: String?) throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ProxyError.bind("could not create a socket") }
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(requested).bigEndian
        // loopback only, unless phones on the network were asked for
        address.sin_addr = in_addr(s_addr: (allowsNetwork ? UInt32(0) : UInt32(0x7f000001)).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 128) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw ProxyError.bind(requested == 0 ? "no free port: \(reason)" : "port \(requested) is not available: \(reason)")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: actual.sin_port))
        lock.withLock {
            listeners.append(Listener(descriptor: descriptor, port: port, deviceId: deviceId))
            running = true
        }
        let thread = Thread { [weak self] in self?.acceptLoop(descriptor, deviceId: deviceId) }
        thread.name = deviceId == nil ? "deckhand.proxy.accept" : "deckhand.proxy.accept.device"
        thread.start()
        return port
    }

    public func stop() {
        let (open, connected) = lock.withLock { () -> ([Listener], [any ByteChannel]) in
            running = false
            defer {
                listeners = []
                connections = [:]
            }
            return (listeners, Array(connections.values))
        }
        open.forEach(close)
        connected.forEach { $0.close() }
    }

    private func close(_ listener: Listener) {
        shutdown(listener.descriptor, SHUT_RDWR)
        Darwin.close(listener.descriptor)
    }

    private func acceptLoop(_ descriptor: Int32, deviceId: String?) {
        while lock.withLock({ running && listeners.contains { $0.descriptor == descriptor } }) {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            guard lock.withLock({ connections.count }) < options.maxConnections else {
                Darwin.close(client)
                continue
            }
            let channel = SocketChannel(descriptor: client)
            let thread = Thread { [self] in serve(channel, deviceId: deviceId) }
            thread.name = "deckhand.proxy.client"
            thread.start()
        }
    }

    fileprivate func track(_ channel: any ByteChannel) {
        lock.withLock { connections[ObjectIdentifier(channel)] = channel }
    }

    fileprivate func untrack(_ channel: any ByteChannel) {
        _ = lock.withLock { connections.removeValue(forKey: ObjectIdentifier(channel)) }
    }

    fileprivate func makeFlowId() -> Int {
        lock.withLock {
            defer { nextFlowId += 1 }
            return nextFlowId
        }
    }

    // MARK: A client connection

    private func serve(_ socket: SocketChannel, deviceId: String?) {
        track(socket)
        defer {
            socket.close()
            untrack(socket)
        }
        let peer = peer(of: socket.descriptor)
        let client: ClientInfo
        if let deviceId {
            // reached through the device's own port: nothing to look up
            client = ClientInfo(app: "Android (adb)", deviceId: deviceId)
        } else if let peer, peer.address != "127.0.0.1" {
            client = ClientInfo(app: "Device \(peer.address)", remoteAddress: peer.address)
        } else {
            client = peer.map { attribution.client(forLocalPort: $0.port) } ?? .unknown
        }
        let session = ProxySession(server: self, socket: socket, client: client)
        session.run()
    }

    private func peer(of descriptor: Int32) -> (address: String, port: Int)? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(descriptor, $0, &length) }
        }
        guard result == 0 else { return nil }
        let bytes = UInt32(bigEndian: address.sin_addr.s_addr)
        let text = "\(bytes >> 24).\((bytes >> 16) & 255).\((bytes >> 8) & 255).\(bytes & 255)"
        return (text, Int(UInt16(bigEndian: address.sin_port)))
    }

    // MARK: Hosts the client refuses to be decrypted for

    private var passedThrough: Set<String> = []

    private func passThroughKey(_ host: String, _ client: ClientInfo) -> String { "\(client.app ?? "")|\(host.lowercased())" }

    fileprivate func passThrough(host: String, client: ClientInfo) {
        let (inserted, hosts) = lock.withLock { () -> (Bool, [String]) in
            (passedThrough.insert(passThroughKey(host, client)).inserted, passedThrough.sorted())
        }
        guard inserted, let path = options.learnedHostsPath else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? JSONEncoder().encode(hosts).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    fileprivate func isPassedThrough(host: String, client: ClientInfo) -> Bool {
        lock.withLock { passedThrough.contains(passThroughKey(host, client)) }
    }

    /// Decrypt again the hosts that were let through because an app rejected the certificate, e.g. after it was installed.
    public func forgetPassedThroughHosts() {
        lock.withLock { passedThrough = [] }
        if let path = options.learnedHostsPath { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Whether a host name or address leads back to this proxy, so requests for it must not be forwarded to itself.
    fileprivate func isOwnAddress(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || LocalNetwork.ipv4Addresses().contains(host)
    }

    fileprivate func publish(_ flow: HTTPFlow) { onFlow(flow) }
    fileprivate var authorityRef: CertificateAuthority { authority }
}

/// Everything about one client connection: its requests, its pooled upstream connections, its tunnels.
private final class ProxySession {
    let server: ProxyServer
    let socket: SocketChannel
    let client: ClientInfo
    var upstreams: [String: UpstreamConnection] = [:]
    var options: ProxyOptions { server.options }

    struct UpstreamConnection {
        let channel: any ByteChannel
        let reader: ByteReader
    }

    init(server: ProxyServer, socket: SocketChannel, client: ClientInfo) {
        self.server = server
        self.socket = socket
        self.client = client
    }

    /// False for clients that are only forwarded.
    private var inspected: Bool { options.inspects(client) }

    /// Flows of clients that are only forwarded are not reported.
    private func publish(_ flow: HTTPFlow) {
        if inspected { server.publish(flow) }
    }

    /// The pause a request or a new connection waits for, and whether the network is down.
    private func connectionDelays() -> (failed: Bool, latency: TimeInterval) {
        guard inspected else { return (false, 0) }
        let limits = server.conditionsBox(for: client).value
        return (limits.offline, Double(limits.latencyMs) / 1000)
    }

    func run() {
        if inspected { socket.conditions = server.conditionsBox(for: client) }
        defer { upstreams.values.forEach { server.untrack($0.channel); $0.channel.close() } }
        let reader = ByteReader(socket)
        do {
            while let data = try reader.read(through: HTTPProtocol.crlfcrlf) {
                let head = try HTTPProtocol.parseRequestHead(data)
                if head.method == "CONNECT" {
                    handleConnect(head, reader: reader)
                    return
                }
                if serveLocalPage(head) { return }
                let keepAlive = exchange(head, reader: reader, client: socket, scheme: "http", fixedAuthority: nil)
                if !keepAlive { return }
            }
        } catch {
            // a client that sent garbage or went away: nothing to show
        }
    }

    // MARK: CONNECT

    private func handleConnect(_ head: HTTPRequestHead, reader: ByteReader) {
        let (host, port) = HTTPProtocol.splitAuthority(head.target, defaultPort: 443)
        var flow = HTTPFlow(id: server.makeFlowId(), client: client, scheme: "https", host: host, port: port,
                            method: "CONNECT", path: "")
        flow.requestHeaders = head.headers
        flow.bodyLimit = options.bodyLimit

        let delays = connectionDelays()
        if delays.failed {
            flow.state = .failed
            flow.error = "Offline: the network conditions are set to no connection"
            flow.isTunnel = true
            flow.finishedAt = Date()
            publish(flow)
            return
        }
        if delays.latency > 0 { Thread.sleep(forTimeInterval: delays.latency) }

        guard inspected else {
            tunnel(host: host, port: port, flow: &flow, reason: nil, record: false)
            return
        }
        guard options.interceptHTTPS, !options.bypasses(host) else {
            tunnel(host: host, port: port, flow: &flow, reason: options.interceptHTTPS ? "excluded from interception" : nil)
            return
        }
        // an app that rejected the certificate once would only fail again: let it through untouched from now on
        if server.isPassedThrough(host: host, client: client) {
            tunnel(host: host, port: port, flow: &flow, reason: "not decrypted: the app does not trust the Deckhand certificate")
            return
        }
        do {
            try socket.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        } catch { return }
        // only a TLS handshake (0x16) can be decrypted; any other protocol inside CONNECT is tunnelled as is
        guard let first = socket.peekByte() else { return }
        guard first == 0x16 else {
            tunnel(host: host, port: port, flow: &flow, reason: "not TLS", alreadyAccepted: true)
            return
        }
        let tls: TLSChannel
        do {
            let root = try server.authorityRef.certificate()
            tls = try TLSChannel.accept(socket, fallbackName: host, identity: { try server.authorityRef.identity(for: $0) },
                                        root: root)
        } catch {
            flow.state = .failed
            flow.finishedAt = Date()
            flow.error = "TLS handshake with the client failed (\(error)). The app probably does not trust the Deckhand certificate; this host is passed through undecrypted from now on."
            flow.isTunnel = true
            server.passThrough(host: host, client: client)
            publish(flow)
            return
        }
        server.track(tls)
        defer { server.untrack(tls) }
        let tlsReader = ByteReader(tls)
        do {
            while let data = try tlsReader.read(through: HTTPProtocol.crlfcrlf) {
                let request = try HTTPProtocol.parseRequestHead(data)
                if !exchange(request, reader: tlsReader, client: tls, scheme: "https", fixedAuthority: (host, port)) { return }
            }
        } catch {
            // the app closed the connection or sent something that is not HTTP
        }
    }

    /// Relays bytes untouched in both directions, as a flow that only shows the connection.
    private func tunnel(host: String, port: Int, flow: inout HTTPFlow, reason: String?, alreadyAccepted: Bool = false,
                        record: Bool = true) {
        flow.isTunnel = true
        flow.path = reason.map { "(\($0))" } ?? ""
        let upstream: SocketChannel
        do {
            upstream = try SocketChannel.connect(host: host, port: port)
        } catch {
            if !alreadyAccepted { try? socket.write(Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".utf8)) }
            flow.state = .failed
            flow.error = "\(error)"
            flow.finishedAt = Date()
            if record { publish(flow) }
            return
        }
        server.track(upstream)
        defer {
            server.untrack(upstream)
            upstream.close()
        }
        if !alreadyAccepted {
            guard (try? socket.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))) != nil else { return }
        }
        flow.state = .receiving
        flow.status = 200
        flow.reason = "Connection Established"
        if record { publish(flow) }
        relayBidirectionally(socket, upstream)
        flow.state = .complete
        flow.finishedAt = Date()
        if record { publish(flow) }
    }

    // MARK: One request and its response

    /// Returns whether the client connection may carry another request.
    private func exchange(_ head: HTTPRequestHead, reader: ByteReader, client channel: any ByteChannel, scheme: String,
                          fixedAuthority: (String, Int)?) -> Bool {
        var request = head
        let defaultPort = scheme == "https" ? 443 : 80
        let host: String
        let port: Int
        var path = request.target
        if let (fixedHost, fixedPort) = fixedAuthority {
            (host, port) = (fixedHost, fixedPort)
        } else if let url = URL(string: request.target), let urlHost = url.host, request.target.hasPrefix("http") {
            host = urlHost
            port = url.port ?? defaultPort
            path = (url.path.isEmpty ? "/" : url.path) + (url.query.map { "?" + $0 } ?? "")
            if let raw = request.target.range(of: "://") {
                // keep the query exactly as sent
                let afterScheme = request.target[raw.upperBound...]
                if let slash = afterScheme.firstIndex(of: "/") { path = String(afterScheme[slash...]) }
            }
        } else if let authority = request.headers.value(for: "Host") {
            (host, port) = HTTPProtocol.splitAuthority(authority, defaultPort: defaultPort)
        } else {
            respond(channel, status: 400, text: "Deckhand proxy: the request names no host")
            return false
        }

        var flow = HTTPFlow(id: server.makeFlowId(), client: client, scheme: scheme, host: host, port: port,
                            method: request.method, path: path, httpVersion: request.version)
        flow.requestHeaders = request.headers
        flow.bodyLimit = options.bodyLimit
        publish(flow)

        let delays = connectionDelays()
        if delays.failed {
            fail(&flow, "Offline: the network conditions are set to no connection", client: channel, respondWith: nil)
            return false
        }
        if delays.latency > 0 { Thread.sleep(forTimeInterval: delays.latency) }

        // the rules of the person using Deckhand, for the clients that are inspected
        if inspected, let rule = options.rules?.match(method: request.method, url: flow.urlString) {
            flow.ruleName = rule.title
            switch rule.action {
            case .delay(let milliseconds): Thread.sleep(forTimeInterval: Double(milliseconds) / 1000)
            case .block:
                drainBody(of: request, from: reader, into: &flow)
                fail(&flow, "Blocked by the rule “\(rule.title)”", client: channel, respondWith: nil)
                return false
            case .respond(let response):
                return answer(&flow, with: response, request: request, reader: reader, client: channel)
            case .mapLocal(let path, let status):
                return answer(&flow, with: rule.localResponse(path: path, status: status), request: request, reader: reader, client: channel)
            }
        }

        // forward in origin form, minus the headers that only concern the proxy
        request.target = path
        request.headers.removeAll { ["proxy-connection", "proxy-authorization"].contains($0.name.lowercased()) }
        let isUpgrade = request.headers.hasToken("upgrade", in: "Connection")

        let upstream: UpstreamConnection
        do {
            upstream = try upstreamConnection(scheme: scheme, host: host, port: port)
        } catch {
            fail(&flow, "\(error)", client: channel, respondWith: 502)
            return false
        }

        var responseStarted = false
        do {
            try upstream.channel.write(HTTPProtocol.serialize(request))
            let requestFraming = HTTPProtocol.framing(forRequest: request)
            let requestCapture = BodyCapture(limit: options.bodyLimit)
            let expectsContinue = request.headers.value(for: "Expect")?.lowercased().contains("100-continue") == true

            var bodySent = false
            if !expectsContinue {
                try BodyRelay.relay(requestFraming, from: reader, to: upstream.channel, capture: requestCapture)
                bodySent = true
                flow.requestSentAt = Date()
            }
            flow.requestBody = requestCapture.data
            flow.requestBodySize = requestCapture.total
            publish(flow)

            // interim responses (100 Continue, 103 Early Hints) go to the client untouched
            var response: HTTPResponseHead
            while true {
                guard let data = try upstream.reader.read(through: HTTPProtocol.crlfcrlf) else {
                    throw ChannelError("the server closed the connection without answering")
                }
                response = try HTTPProtocol.parseResponseHead(data)
                guard (100...199).contains(response.status), response.status != 101 else { break }
                try channel.write(data)
                responseStarted = true
                if expectsContinue, !bodySent, response.status == 100 {
                    try BodyRelay.relay(requestFraming, from: reader, to: upstream.channel, capture: requestCapture)
                    bodySent = true
                    flow.requestSentAt = Date()
                    flow.requestBody = requestCapture.data
                    flow.requestBodySize = requestCapture.total
                }
            }
            if expectsContinue, !bodySent { flow.requestSentAt = Date() }   // the server answered without wanting the body

            flow.status = response.status
            flow.reason = response.reason
            flow.responseHeaders = response.headers
            flow.firstByteAt = Date()
            flow.state = .receiving
            publish(flow)

            try channel.write(HTTPProtocol.serialize(response))
            responseStarted = true

            if response.status == 101 && isUpgrade {
                flow.isWebSocket = response.headers.value(for: "Upgrade")?.lowercased() == "websocket"
                flow.state = .complete
                flow.finishedAt = Date()
                publish(flow)
                relayBidirectionally(channel, upstream.channel, clientReader: reader, upstreamReader: upstream.reader)
                dropUpstream(scheme: scheme, host: host, port: port)
                return false
            }

            let framing = HTTPProtocol.framing(forResponse: response, requestMethod: request.method)
            let responseCapture = BodyCapture(limit: options.bodyLimit)
            try BodyRelay.relay(framing, from: upstream.reader, to: channel, capture: responseCapture)
            flow.responseBody = responseCapture.data
            flow.responseBodySize = responseCapture.total
            flow.state = .complete
            flow.finishedAt = Date()
            publish(flow)

            let upstreamReusable = HTTPProtocol.keepsAlive(version: response.version, headers: response.headers) && framing != .untilClose
            if !upstreamReusable { dropUpstream(scheme: scheme, host: host, port: port) }
            return upstreamReusable && HTTPProtocol.keepsAlive(version: request.version, headers: request.headers)
        } catch {
            dropUpstream(scheme: scheme, host: host, port: port)
            fail(&flow, "\(error)", client: channel, respondWith: responseStarted ? nil : 502)
            return false
        }
    }

    /// Reads the body of a request that is not going to a server, so the connection stays in step and the flow has it.
    private func drainBody(of request: HTTPRequestHead, from reader: ByteReader, into flow: inout HTTPFlow) {
        let capture = BodyCapture(limit: options.bodyLimit)
        try? BodyRelay.relay(HTTPProtocol.framing(forRequest: request), from: reader, to: nil, capture: capture)
        flow.requestBody = capture.data
        flow.requestBodySize = capture.total
    }

    /// Answers a request with a response of a rule. Whether the connection may carry another request.
    private func answer(_ flow: inout HTTPFlow, with response: MockResponse, request: HTTPRequestHead, reader: ByteReader,
                        client channel: any ByteChannel) -> Bool {
        drainBody(of: request, from: reader, into: &flow)
        flow.requestSentAt = Date()
        flow.status = response.status
        flow.reason = MockResponse.reason(response.status)
        flow.responseHeaders = response.headers + [HTTPHeader("X-Deckhand-Rule", "mocked")]
        flow.responseBody = response.body
        flow.responseBodySize = response.body.count
        flow.firstByteAt = Date()
        do {
            try channel.write(response.bytes(forMethod: request.method))
        } catch {
            fail(&flow, "\(error)", client: channel, respondWith: nil)
            return false
        }
        flow.state = .complete
        flow.finishedAt = Date()
        publish(flow)
        return HTTPProtocol.keepsAlive(version: request.version, headers: request.headers)
    }

    private func fail(_ flow: inout HTTPFlow, _ message: String, client channel: any ByteChannel, respondWith status: Int?) {
        flow.state = .failed
        flow.error = message
        flow.finishedAt = Date()
        publish(flow)
        if let status { respond(channel, status: status, text: "Deckhand proxy: \(message)") }
    }

    /// `http://deckhand.proxy` (through the proxy) or the proxy's own address: the page a phone opens to get the certificate.
    private func serveLocalPage(_ head: HTTPRequestHead) -> Bool {
        guard head.method == "GET" || head.method == "HEAD" else { return false }
        var path = head.target
        if !path.hasPrefix("/") {
            guard let url = URL(string: head.target), let host = url.host?.lowercased(),
                  host == "deckhand.proxy" || (url.port == server.port && server.isOwnAddress(host))
            else { return false }
            path = url.path.isEmpty ? "/" : url.path
        }
        path = path.split(separator: "?").first.map(String.init) ?? "/"
        let body: Data
        let type: String
        var extra = ""
        if ["/ca.crt", "/ca.pem", "/cert", "/certificate"].contains(path), let pem = try? server.authorityRef.certificatePEM() {
            body = Data(pem.utf8)
            type = "application/x-x509-ca-cert"
            extra = "Content-Disposition: attachment; filename=\"Deckhand.crt\"\r\n"
        } else if path == "/ping" {
            body = Data("Deckhand".utf8)   // what the Android helper checks before it connects its VPN
            type = "text/plain; charset=utf-8"
        } else {
            body = Data(Self.landingPage.utf8)
            type = "text/html; charset=utf-8"
        }
        let status = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n\(extra)Cache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n"
        try? socket.write(Data(status.utf8) + (head.method == "HEAD" ? Data() : body))
        return true
    }

    private static let landingPage = """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\
    <title>Deckhand</title><style>body{font:17px -apple-system,system-ui,sans-serif;margin:24px;line-height:1.45}\
    a.b{display:inline-block;background:#0a84ff;color:#fff;padding:12px 18px;border-radius:10px;text-decoration:none;margin:12px 0}</style></head>\
    <body><h2>Deckhand proxy</h2><p>The traffic of this device goes through Deckhand. To read HTTPS, install and trust the Deckhand certificate.</p>\
    <a class="b" href="/ca.crt">Download the certificate</a>\
    <p><b>iPhone and iPad:</b> allow the download, open Settings › Profile Downloaded and install it, then turn it on in \
    Settings › General › About › Certificate Trust Settings.</p>\
    <p><b>Android:</b> Settings › Security › Encryption &amp; credentials › Install a certificate › CA certificate. \
    Apps only trust it if they opt in to user certificates.</p></body></html>
    """

    private func respond(_ channel: any ByteChannel, status: Int, text: String) {
        let reason = status == 502 ? "Bad Gateway" : "Bad Request"
        let body = Data(text.utf8)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nContent-Length: \(body.count)\r\n\r\n"
        try? channel.write(Data(head.utf8) + body)
    }

    // MARK: Upstream

    private func upstreamConnection(scheme: String, host: String, port: Int) throws -> UpstreamConnection {
        let key = "\(scheme)://\(host):\(port)"
        if let pooled = upstreams[key] {
            if pooled.channel.isUsable { return pooled }
            dropUpstream(scheme: scheme, host: host, port: port)
        }
        let socket = try SocketChannel.connect(host: host, port: port)
        let channel: any ByteChannel = scheme == "https"
            ? try TLSChannel.connect(socket, host: host, verify: options.verifyUpstream, anchors: options.upstreamAnchors)
            : socket
        server.track(channel)
        let connection = UpstreamConnection(channel: channel, reader: ByteReader(channel))
        upstreams[key] = connection
        return connection
    }

    private func dropUpstream(scheme: String, host: String, port: Int) {
        if let connection = upstreams.removeValue(forKey: "\(scheme)://\(host):\(port)") {
            server.untrack(connection.channel)
            connection.channel.close()
        }
    }
}

/// Copies bytes both ways until either side closes. Anything a reader already buffered goes first.
private func relayBidirectionally(_ first: any ByteChannel, _ second: any ByteChannel,
                                  clientReader: ByteReader? = nil, upstreamReader: ByteReader? = nil) {
    func pump(from source: any ByteChannel, reader: ByteReader?, to destination: any ByteChannel) {
        do {
            while true {
                let chunk = try reader?.readSome(max: 32 * 1024) ?? source.read(max: 32 * 1024)
                if chunk.isEmpty { break }
                try destination.write(chunk)
            }
        } catch {}
        // closing both ends wakes the thread pumping the other direction
        source.close()
        destination.close()
    }
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        pump(from: second, reader: upstreamReader, to: first)
        done.signal()
    }
    thread.start()
    pump(from: first, reader: clientReader, to: second)
    done.wait()
}
