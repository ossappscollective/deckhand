import CryptoKit
import Darwin
import Foundation
import Security
import Testing
@testable import DeckhandCore

// MARK: Test upstream server

private final class UpstreamServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequestHead, Data) -> (status: Int, headers: [HTTPHeader], body: Data)
    private var listener: Int32 = -1
    private(set) var port = 0
    private let handler: Handler
    private let tls: CertificateAuthority?
    private let lock = NSLock()
    private var requests = 0

    var requestCount: Int { lock.withLock { requests } }

    init(tls: CertificateAuthority? = nil, handler: @escaping Handler) {
        self.tls = tls
        self.handler = handler
    }

    func start() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else { throw ChannelError("test server bind failed") }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        port = Int(UInt16(bigEndian: actual.sin_port))
        let descriptor = listener
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { [self] in serve(SocketChannel(descriptor: client)) }
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
    }

    private func serve(_ socket: SocketChannel) {
        var channel: any ByteChannel = socket
        if let tls {
            guard let root = try? tls.certificate(),
                  let secure = try? TLSChannel.accept(socket, fallbackName: "localhost", identity: { try tls.identity(for: $0) }, root: root)
            else { return }
            channel = secure
        }
        defer { channel.close() }
        let reader = ByteReader(channel)
        while let data = try? reader.read(through: HTTPProtocol.crlfcrlf), let head = try? HTTPProtocol.parseRequestHead(data) {
            let capture = BodyCapture(limit: 1_000_000)
            guard (try? BodyRelay.relay(HTTPProtocol.framing(forRequest: head), from: reader, to: nil, capture: capture)) != nil else { return }
            lock.withLock { requests += 1 }
            let response = handler(head, capture.data)
            var text = "HTTP/1.1 \(response.status) OK\r\n"
            for header in response.headers { text += "\(header.name): \(header.value)\r\n" }
            if response.headers.value(for: "Content-Length") == nil, response.headers.value(for: "Transfer-Encoding") == nil {
                text += "Content-Length: \(response.body.count)\r\n"
            }
            text += "\r\n"
            do { try channel.write(Data(text.utf8) + response.body) } catch { return }
        }
    }
}

// MARK: Helpers

private final class FlowRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: [Int: HTTPFlow] = [:]

    func record(_ flow: HTTPFlow) { lock.withLock { latest[flow.id] = flow } }
    var flows: [HTTPFlow] { lock.withLock { latest.values.sorted { $0.id < $1.id } } }

    func waitForFlows(_ count: Int, where condition: (HTTPFlow) -> Bool = { $0.state == .complete || $0.state == .failed }) async -> [HTTPFlow] {
        for _ in 0..<100 {
            let current = flows
            if current.count >= count, current.prefix(count).allSatisfy(condition) { return current }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return flows
    }
}

private struct NoAttribution: ClientAttributing {
    func client(forLocalPort port: Int) -> ClientInfo { ClientInfo(app: "TestApp", pid: 1) }
}

private func makeAuthority() throws -> CertificateAuthority {
    try CertificateAuthority(directory: NSTemporaryDirectory() + "bb-proxy-ca-\(UUID().uuidString)")
}

private func session(proxyPort: Int, delegate: URLSessionDelegate? = nil) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [
        "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": proxyPort,
        "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": proxyPort
    ]
    configuration.timeoutIntervalForRequest = 10
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
}

/// Runs the system curl through the proxy: the exact client a developer would point at it.
private func curl(proxyPort: Int, url: String, caFile: String? = nil, timeout: Int = 10) async throws -> (exit: Int32, body: String, code: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var arguments = ["-sS", "-m", String(timeout), "-x", "http://127.0.0.1:\(proxyPort)", "-w", "\n%{http_code}", "--noproxy", ""]
    if let caFile { arguments += ["--cacert", caFile] }
    process.arguments = arguments + [url]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    let parts = text.components(separatedBy: "\n")
    return (process.terminationStatus, parts.dropLast().joined(separator: "\n"), parts.last ?? "")
}

private func startProxy(_ authority: CertificateAuthority, options: ProxyOptions = ProxyOptions(),
                         recorder: FlowRecorder) throws -> ProxyServer {
    var options = options
    options.port = 0
    let proxy = ProxyServer(authority: authority, attribution: NoAttribution(), options: options) { recorder.record($0) }
    try proxy.start()
    return proxy
}

private let jsonHandler: UpstreamServer.Handler = { head, body in
    let payload = #"{"path":"\#(head.target)","method":"\#(head.method)","received":\#(body.count)}"#
    return (200, [HTTPHeader("Content-Type", "application/json"), HTTPHeader("X-Test", "yes")], Data(payload.utf8))
}

// MARK: Tests

@Test func plainHTTPIsForwardedAndRecorded() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }

    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(upstream.port)/items?page=2")!)
    request.httpMethod = "POST"
    request.httpBody = Data("hello".utf8)
    request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    let (data, response) = try await session(proxyPort: proxy.port).data(for: request)

    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Test") == "yes")
    #expect(String(decoding: data, as: UTF8.self) == #"{"path":"/items?page=2","method":"POST","received":5}"#)

    let flows = await recorder.waitForFlows(1)
    let flow = try #require(flows.first)
    #expect(flow.state == .complete)
    #expect(flow.method == "POST")
    #expect(flow.scheme == "http")
    #expect(flow.host == "127.0.0.1" && flow.port == upstream.port)
    #expect(flow.path == "/items?page=2")
    #expect(flow.status == 200)
    #expect(flow.requestBody == Data("hello".utf8))
    #expect(flow.responseMimeType == "application/json")
    #expect(String(decoding: flow.responseBody, as: UTF8.self).contains("\"received\":5"))
    #expect(flow.requestHeaders.value(for: "Content-Type") == "text/plain")
    #expect(flow.client.app == "TestApp")
    #expect(flow.duration != nil)
}

@Test func httpsIsDecryptedWithTheDeckhandCertificateAndRecorded() async throws {
    let authority = try makeAuthority()
    let upstreamAuthority = try makeAuthority()
    defer {
        try? FileManager.default.removeItem(atPath: authority.directory)
        try? FileManager.default.removeItem(atPath: upstreamAuthority.directory)
    }
    let upstream = UpstreamServer(tls: upstreamAuthority, handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.verifyUpstream = false   // the test server is signed by a private CA
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }

    let result = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/secure", caFile: authority.certificatePath)
    #expect(result.exit == 0)
    #expect(result.code == "200")
    #expect(result.body.contains("\"path\":\"/secure\""))

    let flows = await recorder.waitForFlows(1) { $0.state == .complete && !$0.isTunnel }
    let decrypted = try #require(flows.first { $0.method == "GET" })
    #expect(decrypted.scheme == "https")
    #expect(decrypted.host == "localhost")
    #expect(decrypted.path == "/secure")
    #expect(decrypted.status == 200)
    #expect(decrypted.urlString == "https://localhost:\(upstream.port)/secure")
}

@Test func theProxyChecksTheRealServersCertificate() async throws {
    let authority = try makeAuthority()
    let upstreamAuthority = try makeAuthority()
    defer {
        try? FileManager.default.removeItem(atPath: authority.directory)
        try? FileManager.default.removeItem(atPath: upstreamAuthority.directory)
    }
    let upstream = UpstreamServer(tls: upstreamAuthority, handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)   // verifyUpstream stays on
    defer { proxy.stop() }

    let result = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/", caFile: authority.certificatePath)
    #expect(result.code == "502")   // the proxy refused the untrusted server
    #expect(result.body.contains("not trusted"))
    let flows = await recorder.waitForFlows(1) { $0.state == .failed }
    #expect(flows.first { $0.state == .failed }?.error?.contains("not trusted") == true)
}

@Test func anAppThatDoesNotTrustTheCertificateProducesAFailedConnectionFlow() async throws {
    let authority = try makeAuthority()
    let upstreamAuthority = try makeAuthority()
    defer {
        try? FileManager.default.removeItem(atPath: authority.directory)
        try? FileManager.default.removeItem(atPath: upstreamAuthority.directory)
    }
    let upstream = UpstreamServer(tls: upstreamAuthority, handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.verifyUpstream = false
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }

    // the default trust store does not know the Deckhand root
    let result = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/")
    #expect(result.exit != 0)
    let flows = await recorder.waitForFlows(1) { $0.state == .failed }
    let failed = try #require(flows.first)
    #expect(failed.method == "CONNECT")
    #expect(failed.error?.contains("TLS handshake") == true)
}

@Test func keepAliveConnectionsCarryManyRequestsAndEachIsRecorded() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    let client = session(proxyPort: proxy.port)
    for index in 1...3 {
        _ = try await client.data(from: URL(string: "http://127.0.0.1:\(upstream.port)/n\(index)")!)
    }
    let flows = await recorder.waitForFlows(3)
    #expect(flows.map(\.path) == ["/n1", "/n2", "/n3"])
    #expect(upstream.requestCount == 3)
}

@Test func anUnreachableServerBecomesABadGatewayAndAFailedFlow() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    let (data, response) = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:1/")!)
    #expect((response as? HTTPURLResponse)?.statusCode == 502)
    #expect(String(decoding: data, as: UTF8.self).contains("Deckhand proxy"))
    let flows = await recorder.waitForFlows(1)
    #expect(flows.first?.state == .failed)
}

@Test func excludedHostsAreTunnelledWithoutDecryption() async throws {
    let authority = try makeAuthority()
    let upstreamAuthority = try makeAuthority()
    defer {
        try? FileManager.default.removeItem(atPath: authority.directory)
        try? FileManager.default.removeItem(atPath: upstreamAuthority.directory)
    }
    let upstream = UpstreamServer(tls: upstreamAuthority, handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.bypassHosts = ["localhost"]
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }

    // the app talks to the real server directly, so it trusts the real server's CA
    // under the load of the whole suite one connection can be reset: a second try tells that from a real failure
    var result = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/direct", caFile: upstreamAuthority.certificatePath)
    if result.exit != 0 {
        result = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/direct", caFile: upstreamAuthority.certificatePath)
    }
    #expect(result.code == "200")
    #expect(result.body.contains("/direct"))
    let flows = await recorder.waitForFlows(1) { $0.isTunnel && $0.state == .complete || $0.state == .failed }
    let tunnel = try #require(flows.first)
    #expect(tunnel.isTunnel)
    #expect(tunnel.method == "CONNECT")
    #expect(tunnel.path.contains("excluded"))
}

@Test func bodiesAreCappedForDisplayButStillRelayedWhole() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let big = Data(repeating: 0x41, count: 300_000)
    let upstream = UpstreamServer { _, _ in (200, [HTTPHeader("Content-Type", "application/octet-stream")], big) }
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.bodyLimit = 1000
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }
    let (data, _) = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:\(upstream.port)/big")!)
    #expect(data.count == 300_000)
    let flow = try #require(await recorder.waitForFlows(1).first)
    #expect(flow.responseBody.count == 1000)
    #expect(flow.responseBodySize == 300_000)
    #expect(flow.isResponseBodyTruncated)
}

@Test func chunkedResponsesAreDecodedForDisplayAndRelayedIntact() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let chunked = Data("5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".utf8)
    let upstream = UpstreamServer { _, _ in (200, [HTTPHeader("Transfer-Encoding", "chunked"), HTTPHeader("Content-Type", "text/plain")], chunked) }
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    let (data, _) = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:\(upstream.port)/stream")!)
    #expect(String(decoding: data, as: UTF8.self) == "hello world")
    let flow = try #require(await recorder.waitForFlows(1).first)
    #expect(String(decoding: flow.responseBody, as: UTF8.self) == "hello world")
}

@Test func clientsThatAreNotInspectedAreForwardedWithoutBeingRecorded() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.inspects = { $0.app == "SomeSimulatorApp" }   // the test client is "TestApp"
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }
    let (data, response) = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:\(upstream.port)/quiet")!)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self).contains("/quiet"))
    try await Task.sleep(for: .milliseconds(300))
    #expect(recorder.flows.isEmpty)
}

@Test func mobileClientsAreRecognisedByTheirDeviceOrToolchain() {
    let inspect = ProxyOptions.inspectsMobile
    #expect(inspect(ClientInfo(app: "MyApp", deviceId: "UDID")))
    #expect(inspect(ClientInfo(app: "Android (adb)")))
    #expect(inspect(ClientInfo(app: "Android emulator")))
    #expect(inspect(ClientInfo(app: "Device 192.168.1.20", remoteAddress: "192.168.1.20")))
    #expect(!inspect(ClientInfo(app: "Slack")))
    #expect(ProxyOptions().bypasses("gateway.icloud.com") && ProxyOptions().bypasses("apple.com"))
    #expect(!ProxyOptions().bypasses("example.com"))
}

@Test func simulatorDevicesAreFoundFromAProcessArgumentVector() {
    let args = ["/Library/Developer/CoreSimulator/Volumes/iOS/launchd_sim",
                "/Users/me/Library/Developer/CoreSimulator/Devices/1EB213BB-A1D3-4AF1-A605-811C95037A68/data/var/run/launchd_bootstrap.plist"]
    #expect(LsofAttribution.udid(inArguments: args) == "1EB213BB-A1D3-4AF1-A605-811C95037A68")
    #expect(LsofAttribution.udid(inArguments: ["/usr/bin/curl", "-x", "/some/Devices/1EB213BB-A1D3-4AF1-A605-811C95037A68/x"]) == nil)
    #expect(LsofAttribution.arguments(of: getpid()).first?.isEmpty == false)   // this very process, through sysctl
    #expect(LsofAttribution.simulatorUDID(ofProcess: Int(getpid())) == nil)
}

@Test func theProxyServesTheCertificateToPhonesAndIsNotRecorded() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    // a phone that typed the proxy's own address, and one that went through the proxy to deckhand.proxy
    for url in ["http://127.0.0.1:\(proxy.port)/ca.crt", "http://deckhand.proxy/ca.crt"] {
        let result = try await curl(proxyPort: proxy.port, url: url)
        #expect(result.code == "200")
        #expect(result.body.hasPrefix("-----BEGIN CERTIFICATE-----"))
    }
    let page = try await curl(proxyPort: proxy.port, url: "http://deckhand.proxy/")
    #expect(page.body.contains("Download the certificate"))
    try await Task.sleep(for: .milliseconds(200))
    #expect(recorder.flows.isEmpty)
}

@Test func aPortOfZeroPicksAFreePortAndABusyOneIsReported() throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    var options = ProxyOptions()
    options.port = 0
    let first = ProxyServer(authority: authority, attribution: NoAttribution(), options: options) { _ in }
    try first.start()
    defer { first.stop() }
    #expect(first.port > 0)
    options.port = first.port
    let second = ProxyServer(authority: authority, attribution: NoAttribution(), options: options) { _ in }
    #expect(throws: ProxyError.self) { try second.start() }
}

@Test func localAddressesAreIPv4Numbers() {
    for address in LocalNetwork.ipv4Addresses() {
        #expect(address.split(separator: ".").count == 4 && !address.hasPrefix("127."))
    }
}

@Test func helperAppIsDrivenThroughItsWindowlessActivity() {
    let watch = DeviceProxySetup.helperArguments("watch")
    // the one that has no window: the screen of the phone does not flash at each command
    #expect(watch.starts(with: ["shell", "am", "start", "-n", "com.deckhand.helper/.CommandActivity"]))
    #expect(watch.contains("watch") && watch.contains("8899"))
    #expect(DeviceProxySetup.helperArguments("stop").contains("stop"))
}

@Test func thePingPageAnswersTheHelper() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    defer { proxy.stop() }
    let result = try await curl(proxyPort: proxy.port, url: "http://deckhand.proxy/ping")
    #expect(result.code == "200" && result.body == "Deckhand")
}

@Test func aHostWhoseClientRejectedTheCertificateIsThenTunnelled() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    // curl without the Deckhand certificate rejects it, as an app that ignores the user certificate store does
    let first = try await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/x")
    #expect(first.exit != 0)
    try await Task.sleep(for: .milliseconds(400))
    #expect(recorder.flows.contains { $0.state == .failed })
    // the next attempt is not decrypted: it reaches the server (which does not speak TLS here, so it still fails) and is shown as a tunnel
    _ = try? await curl(proxyPort: proxy.port, url: "https://localhost:\(upstream.port)/x", timeout: 1)
    try await Task.sleep(for: .milliseconds(400))
    #expect(recorder.flows.contains { $0.isTunnel && $0.path.contains("does not trust") })
    proxy.forgetPassedThroughHosts()
}

@Test func aHostThatRejectedTheCertificateStaysTunnelledAfterARestart() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let store = NSTemporaryDirectory() + "pinned-hosts-\(UUID().uuidString).json"
    defer { try? FileManager.default.removeItem(atPath: store) }
    var options = ProxyOptions()
    options.learnedHostsPath = store
    let first = try startProxy(authority, options: options, recorder: FlowRecorder())
    let attempt = try await curl(proxyPort: first.port, url: "https://localhost:\(upstream.port)/x")
    #expect(attempt.exit != 0)
    try await Task.sleep(for: .milliseconds(400))
    first.stop()
    #expect(FileManager.default.fileExists(atPath: store))

    // a new run starts with what the last one learned: the first connection is already left alone
    let recorder = FlowRecorder()
    let second = try startProxy(authority, options: options, recorder: recorder)
    defer { second.stop() }
    _ = try? await curl(proxyPort: second.port, url: "https://localhost:\(upstream.port)/x", timeout: 1)
    try await Task.sleep(for: .milliseconds(400))
    #expect(recorder.flows.allSatisfy { $0.state != .failed || !($0.error ?? "").hasPrefix("TLS handshake") })
    #expect(recorder.flows.contains { $0.isTunnel && $0.path.contains("does not trust") })
    second.forgetPassedThroughHosts()
    #expect(!FileManager.default.fileExists(atPath: store))
}

@Test func theHostsOfPinningGoogleServicesAreNotDecrypted() {
    let options = ProxyOptions()
    #expect(options.bypasses("infinitedata-pa.googleapis.com"))
    #expect(options.bypasses("firebaselogging-pa.googleapis.com"))
    #expect(options.bypasses("region1.app-measurement.com"))
    #expect(options.bypasses("firebase-settings.crashlytics.com"))
    #expect(options.bypasses("android.apis.google.com"))
    // the APIs an app of the person's own calls stay visible
    #expect(!options.bypasses("firestore.googleapis.com"))
    #expect(!options.bypasses("maps.googleapis.com"))
}

// MARK: Android trust

private func trustSetup(_ runner: MockShellRunner) throws -> (DeviceProxySetup, CertificateAuthority, Device) {
    let authority = try makeAuthority()
    let setup = DeviceProxySetup(runner: runner, sdk: AndroidSDK(root: "/sdk"), authority: authority)
    let device = Device(id: "emu", name: "Emu", platform: .android, osVersion: "16", state: .running, serial: "emulator-5554")
    return (setup, authority, device)
}

@Test func androidTrustIsSystemWhenTheCertificateIsInTheSystemStore() async throws {
    let runner = MockShellRunner()
    let (setup, authority, device) = try trustSetup(runner)
    let pem = try #require(FileManager.default.contents(atPath: authority.certificatePath))
    let digest = SHA256.hash(data: pem).map { String(format: "%02x", $0) }.joined()
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell getprop ro.build.version.sdk"] = .success("36")
    // the name of the certificate in the store is its subject hash
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.arguments = ["x509", "-inform", "PEM", "-subject_hash_old", "-noout", "-in", authority.certificatePath]
    let out = Pipe(); process.standardOutput = out
    try process.run(); process.waitUntilExit()
    let name = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell sha256sum /system/etc/security/cacerts/\(name).0"] = .success("\(digest)  /system/etc/security/cacerts/\(name).0")
    #expect(await setup.androidTrust(on: device) == .system)
}

@Test func androidTrustIsRootableOnADebuggableBuildAndLockedOnAProductionOne() async throws {
    for (debuggable, expected) in [("1", AndroidTrust.rootable), ("0", .locked)] {
        let runner = MockShellRunner()
        let (setup, _, device) = try trustSetup(runner)
        runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell getprop ro.build.version.sdk"] = .success("36")
        runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell getprop ro.debuggable"] = .success(debuggable + "\n")
        #expect(await setup.androidTrust(on: device) == expected)
    }
}

@Test func androidTrustIsUnknownWithoutADevice() async throws {
    let runner = MockShellRunner()
    let (setup, _, device) = try trustSetup(runner)
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell getprop ro.build.version.sdk"] = .failure(ShellError(command: "adb", exitCode: 1, stderr: "offline"))
    #expect(await setup.androidTrust(on: device) == nil)
}

@Test func theInjectionScriptBindsTheCertificateWhereAppsReadIt() throws {
    let script = DeviceProxySetup.injectionScript(hash: "abcd1234", remote: "/data/local/tmp/abcd1234.0")
    #expect(script.contains("cp /data/local/tmp/abcd1234.0 $STORE/abcd1234.0"))
    // new apps inherit the zygote's mounts, running apps need their own
    #expect(script.contains("nsenter --mount=/proc/$Z/ns/mnt") && script.contains("nsenter --mount=/proc/$P/ns/mnt"))
    #expect(script.contains("test -f $APEX/abcd1234.0"))
    #expect(script.hasSuffix("echo \(DeviceProxySetup.certificateMarker)"))
    if let path = ProcessInfo.processInfo.environment["DECKHAND_DUMP_SCRIPT"] { try script.write(toFile: path, atomically: true, encoding: .utf8) }
}

@Test func androidTrustIgnoresASystemStoreThatAppsDoNotSee() async throws {
    let runner = MockShellRunner()
    let (setup, authority, device) = try trustSetup(runner)
    let pem = try #require(FileManager.default.contents(atPath: authority.certificatePath))
    let digest = SHA256.hash(data: pem).map { String(format: "%02x", $0) }.joined()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.arguments = ["x509", "-inform", "PEM", "-subject_hash_old", "-noout", "-in", authority.certificatePath]
    let out = Pipe(); process.standardOutput = out
    try process.run(); process.waitUntilExit()
    let name = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let adb = "/sdk/platform-tools/adb -s emulator-5554 shell "
    runner.responses[adb + "getprop ro.build.version.sdk"] = .success("36")
    runner.responses[adb + "sha256sum /system/etc/security/cacerts/\(name).0"] = .success("\(digest)  x")
    // Android 14 and later read the APEX copy, which does not have it
    runner.responses[adb + "[ -d /apex/com.android.conscrypt/cacerts ] && [ ! -f /apex/com.android.conscrypt/cacerts/\(name).0 ] && echo MISSING"] = .success("MISSING\n")
    runner.responses[adb + "getprop ro.debuggable"] = .success("1\n")
    #expect(await setup.androidTrust(on: device) == .rootable)
}

@Test func theBundledHelperVersionMatchesItsGradleVersionCode() throws {
    let gradle = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("DeckhandHelper/app/build.gradle.kts")
    let text = try String(contentsOf: gradle, encoding: .utf8)
    let line = try #require(text.split(separator: "\n").first { $0.contains("versionCode") })
    #expect(line.contains("= \(DeviceProxySetup.helperVersion)"))
}

// MARK: Capture follows the device

@MainActor
@Test func capturingStopsWhenTheCapturedDeviceStops() async throws {
    let runner = MockShellRunner()
    let model = NetworkViewModel(runner: runner, makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let running = Device(id: "sim", name: "Sim", platform: .ios, osVersion: "26", state: .running)
    await model.select(running)
    await model.start(routeMac: false)
    #expect(model.isRunning)
    await model.deviceListChanged([running])
    #expect(model.isRunning)
    await model.deviceListChanged([running.withState(.stopped)])
    #expect(!model.isRunning)
    #expect(model.setupMessage?.contains("stopped") == true)
}

@MainActor
@Test func capturingWithADeviceThatNeverStartedIsLeftAlone() async throws {
    let model = NetworkViewModel(runner: MockShellRunner(), makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let stopped = Device(id: "sim", name: "Sim", platform: .ios, osVersion: "26", state: .stopped)
    await model.select(stopped)
    await model.start(routeMac: false)
    await model.deviceListChanged([stopped])
    #expect(model.isRunning)
    await model.stop()
}

@MainActor
@Test func captureBelongsToEachDevice() async throws {
    let model = NetworkViewModel(runner: MockShellRunner(), makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let a = Device(id: "a", name: "A", platform: .ios, osVersion: "26", state: .running)
    let b = Device(id: "b", name: "B", platform: .ios, osVersion: "26", state: .running)
    await model.select(a)
    await model.start(routeMac: false, for: a)
    #expect(model.isCapturing(a))
    // switching to another device does not make it a captured one
    await model.select(b)
    #expect(!model.isCapturing(b))
    #expect(model.isCapturing(a))
    await model.start(routeMac: false, for: b)
    #expect(model.isCapturing(a) && model.isCapturing(b))
    // the proxy goes on for the other one, and stops with the last
    await model.stopCapture(a)
    #expect(!model.isCapturing(a) && model.isCapturing(b) && model.isRunning)
    await model.stopCapture(b)
    #expect(!model.isRunning)
}

@MainActor
@Test func aDeviceThatStopsLeavesTheOthersCapturing() async throws {
    let model = NetworkViewModel(runner: MockShellRunner(), makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let a = Device(id: "a", name: "A", platform: .ios, osVersion: "26", state: .running)
    let b = Device(id: "b", name: "B", platform: .ios, osVersion: "26", state: .running)
    await model.select(a)
    await model.start(routeMac: false, for: a)
    await model.start(routeMac: false, for: b)
    await model.deviceListChanged([a, b])
    await model.deviceListChanged([a.withState(.stopped), b])
    #expect(!model.isCapturing(a) && model.isCapturing(b))
    #expect(model.setupMessage?.contains("stopped") == true)
    await model.stop()
}

// MARK: Network conditions

private let bigHandler: UpstreamServer.Handler = { _, _ in
    (200, [HTTPHeader("Content-Type", "application/octet-stream")], Data(repeating: 7, count: 16 * 1024))
}

private func seconds(_ work: () async throws -> Void) async rethrows -> TimeInterval {
    let start = Date()
    try await work()
    return Date().timeIntervalSince(start)
}

@Test func latencyIsAddedToEachRequest() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    defer { proxy.stop() }
    let url = "http://127.0.0.1:\(upstream.port)/x"

    let normal = try await seconds { _ = try await curl(proxyPort: proxy.port, url: url) }
    proxy.conditions = NetworkConditions(name: "slow", latencyMs: 600)
    let slow = try await seconds { _ = try await curl(proxyPort: proxy.port, url: url) }
    #expect(slow - normal > 0.5)
}

@Test func downloadSpeedIsLimitedAndLiftedAgain() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: bigHandler)
    try upstream.start()
    defer { upstream.stop() }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    defer { proxy.stop() }
    let url = "http://127.0.0.1:\(upstream.port)/big"

    // 16 KB at 160 kbps is about 0.8 s
    proxy.conditions = NetworkConditions(name: "slow", downKbps: 160)
    let slow = try await seconds { _ = try await curl(proxyPort: proxy.port, url: url) }
    #expect(slow > 0.7)
    proxy.conditions = .online
    let fast = try await seconds { _ = try await curl(proxyPort: proxy.port, url: url) }
    #expect(slow - fast > 0.4)   // relative: an absolute limit depends on the machine
}

@Test func offlineFailsConnectionsAndIsRecorded() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    proxy.conditions = .offlineProfile

    let result = try await curl(proxyPort: proxy.port, url: "http://127.0.0.1:\(upstream.port)/x")
    #expect(result.exit != 0)
    #expect(recorder.flows.contains { $0.state == .failed && $0.error?.contains("Offline") == true })
}

@Test func conditionsPresetsDescribeThemselves() {
    #expect(NetworkConditions.presets.first == .online)
    #expect(NetworkConditions.presets.last?.offline == true)
    let threeG = NetworkConditions.presets.first { $0.name == "3G" }
    #expect(threeG?.summary == "780 kbps down, 330 kbps up, 100 ms")
    #expect(NetworkConditions(name: "x", downKbps: 40_000).summary == "40 Mbps down, unlimited up")
    #expect(!NetworkConditions.online.isLimited)
}

@MainActor
@Test func conditionsGoToTheProxyForSimulatorsAndToTheEmulatorForAndroid() async throws {
    let runner = MockShellRunner()
    let backup = NSTemporaryDirectory() + "deckhand-test-\(UUID().uuidString).json"
    let model = NetworkViewModel(runner: runner, systemProxy: SystemProxy(runner: runner, backupPath: backup),
                                 makeAuthority: { try makeAuthority() }, locateSDK: { AndroidSDK(root: "/sdk") })
    let sim = Device(id: "sim", name: "Sim", platform: .ios, osVersion: "26", state: .running)
    let avd = Device(id: "avd", name: "Pixel", platform: .android, osVersion: "API 36", state: .running, serial: "emulator-5554")
    let threeG = NetworkConditions.presets.first { $0.name == "3G" }!

    await model.select(sim)
    #expect(!model.isCapturing(sim))
    await model.setConditions(threeG)
    #expect(model.conditions == threeG)
    #expect(model.isCapturing(sim))        // the proxy applies it, so capturing was started for it
    #expect(model.setupMessage?.contains("Capturing started") == true)
    #expect(!runner.commands.contains { $0.contains("emu network") })

    await model.select(avd)
    #expect(model.conditions == .online)   // the emulator has its own setting
    await model.setConditions(threeG)
    #expect(runner.commands.contains("/sdk/platform-tools/adb -s emulator-5554 emu network speed 330:780"))
    #expect(!model.isCapturing(avd))       // and needs no capturing
    await model.select(sim)
    #expect(model.conditions == threeG)
    // the capturing that only the slowdown started ends with it
    await model.setConditions(.online)
    #expect(model.conditions == .online)
    #expect(!model.isCapturing(sim) && !model.isRunning)
    // the emulator forgets its network settings when it stops
    await model.select(avd)
    await model.deviceListChanged([avd.withState(.stopped)])
    #expect(model.conditions == .online)
}

@MainActor
@Test func capturingTheUserStartedStaysAfterTheSlowdownEnds() async throws {
    let runner = MockShellRunner()
    let backup = NSTemporaryDirectory() + "deckhand-test-\(UUID().uuidString).json"
    let model = NetworkViewModel(runner: runner, systemProxy: SystemProxy(runner: runner, backupPath: backup),
                                 makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let sim = Device(id: "sim", name: "Sim", platform: .ios, osVersion: "26", state: .running)
    let threeG = NetworkConditions.presets.first { $0.name == "3G" }!
    await model.select(sim)
    await model.start(routeMac: false, for: sim)
    await model.setConditions(threeG)
    #expect(model.conditions == threeG)
    await model.setConditions(.online)
    #expect(model.isCapturing(sim))
    // stopping the capture takes the slowdown with it
    await model.setConditions(threeG)
    await model.stopCapture(sim)
    #expect(model.conditions == .online)
}

@MainActor
@Test func conditionsCanBeSetForADeviceThatIsNotSelected() async throws {
    let runner = MockShellRunner()
    let model = NetworkViewModel(runner: runner, makeAuthority: { try makeAuthority() }, locateSDK: { AndroidSDK(root: "/sdk") })
    let avd = Device(id: "avd", name: "Pixel", platform: .android, osVersion: "API 36", state: .running, serial: "emulator-5554")
    let edge = NetworkConditions.presets.first { $0.name == "Edge" }!
    #expect(model.conditions(for: avd) == .online)
    await model.setConditions(edge, for: avd)
    #expect(model.conditions(for: avd) == edge)
    #expect(model.conditions == .online)        // nothing selected: the panel shows nothing
}

// MARK: Ports of devices

@Test func whatComesThroughADevicesPortIsThatDevicesAndNothingElses() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    var options = ProxyOptions()
    options.inspects = { $0.deviceId != nil || $0.app == "TestApp" }
    let proxy = try startProxy(authority, options: options, recorder: recorder)
    defer { proxy.stop() }
    let first = try proxy.openPort(forDevice: "emulator-A")
    let second = try proxy.openPort(forDevice: "emulator-B")
    #expect(Set([first, second, proxy.port]).count == 3)
    #expect(proxy.port(forDevice: "emulator-A") == first)

    let url = URL(string: "http://127.0.0.1:\(upstream.port)/x")!
    _ = try await session(proxyPort: first).data(from: url)
    _ = try await session(proxyPort: second).data(from: url)
    _ = try await session(proxyPort: proxy.port).data(from: url)

    let flows = await recorder.waitForFlows(3)
    #expect(flows.map(\.client.deviceId) == ["emulator-A", "emulator-B", nil])
}

@Test func openingADevicesPortTwiceGivesTheSamePort() throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    defer { proxy.stop() }
    #expect(try proxy.openPort(forDevice: "A") == proxy.openPort(forDevice: "A"))
}

@Test func aClosedDevicePortRefusesConnectionsAndTheOthersKeepWorking() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, recorder: recorder)
    defer { proxy.stop() }
    let gone = try proxy.openPort(forDevice: "A")
    let kept = try proxy.openPort(forDevice: "B")
    proxy.closePort(forDevice: "A")
    #expect(proxy.port(forDevice: "A") == nil)

    let url = URL(string: "http://127.0.0.1:\(upstream.port)/x")!
    await #expect(throws: (any Error).self) { _ = try await session(proxyPort: gone).data(from: url) }
    _ = try await session(proxyPort: kept).data(from: url)
    #expect((await recorder.waitForFlows(1)).first?.client.deviceId == "B")
}

@Test func stoppingTheProxyClosesTheDevicePortsToo() throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    try proxy.openPort(forDevice: "A")
    proxy.stop()
    #expect(proxy.port(forDevice: "A") == nil)
    #expect(proxy.port == 0)
}

@Test func aDeviceCanBeCutOffWithoutTheOthersNoticing() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let proxy = try startProxy(authority, options: ProxyOptions(), recorder: recorder)
    defer { proxy.stop() }
    let cut = try proxy.openPort(forDevice: "cut")
    let free = try proxy.openPort(forDevice: "free")
    proxy.setConditions(.offlineProfile, forDevice: "cut")
    #expect(proxy.conditions(forDevice: "cut").offline)
    #expect(!proxy.conditions(forDevice: "free").offline)
    #expect(!proxy.conditions.offline)   // what a device without a setting of its own gets

    let url = "http://127.0.0.1:\(upstream.port)/x"
    let refused = try await curl(proxyPort: cut, url: url)
    let served = try await curl(proxyPort: free, url: url)
    #expect(refused.exit != 0)
    #expect(served.exit == 0 && served.code == "200")
}

@Test func theConditionsOfADeviceChangeWhileItsConnectionIsOpen() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let proxy = try startProxy(authority, recorder: FlowRecorder())
    defer { proxy.stop() }
    let port = try proxy.openPort(forDevice: "A")
    let urlSession = session(proxyPort: port)
    let url = URL(string: "http://127.0.0.1:\(upstream.port)/x")!
    _ = try await urlSession.data(from: url)   // keeps its connection
    proxy.setConditions(.offlineProfile, forDevice: "A")
    await #expect(throws: (any Error).self) { _ = try await urlSession.data(from: url) }
    proxy.setConditions(.online, forDevice: "A")
    _ = try await urlSession.data(from: url)
}

@Test func aDeviceStartsWithTheConditionsEveryoneHas() {
    let proxy = ProxyServer(authority: try! makeAuthority(), onFlow: { _ in })
    proxy.conditions = .offlineProfile
    #expect(proxy.conditions(forDevice: "new").offline)
    proxy.setConditions(.online, forDevice: "new")
    #expect(!proxy.conditions(forDevice: "new").offline)
}

// MARK: Several devices

@MainActor
@Test func eachDeviceHasItsOwnSlowdown() async throws {
    let runner = MockShellRunner()
    let backup = NSTemporaryDirectory() + "deckhand-test-\(UUID().uuidString).json"
    let model = NetworkViewModel(runner: runner, systemProxy: SystemProxy(runner: runner, backupPath: backup),
                                 makeAuthority: { try makeAuthority() }, locateSDK: { nil })
    let a = Device(id: "a", name: "A", platform: .ios, osVersion: "26", state: .running)
    let b = Device(id: "b", name: "B", platform: .ios, osVersion: "26", state: .running)
    let threeG = NetworkConditions.presets.first { $0.name == "3G" }!
    let edge = NetworkConditions.presets.first { $0.name == "Edge" }!
    await model.start(routeMac: false, for: b)
    await model.setConditions(threeG, for: a)
    #expect(model.conditions(for: a) == threeG)
    #expect(model.conditions(for: b) == .online)   // the other one did not follow
    await model.setConditions(edge, for: b)
    #expect(model.conditions(for: a) == threeG && model.conditions(for: b) == edge)
    // lifting one ends the capturing the slowdown started for it, and only for it
    await model.setConditions(.online, for: a)
    #expect(!model.isCapturing(a) && model.isCapturing(b))
    #expect(model.conditions(for: b) == edge)
    await model.stop()
}

@MainActor
@Test func anAndroidDeviceIsPointedAtAPortOfItsOwn() async throws {
    let runner = MockShellRunner()
    let adb = "/sdk/platform-tools/adb"
    runner.responses["\(adb) devices"] = .success("List of devices attached\nemulator-5554\tdevice\nemulator-5556\tdevice\n")
    for serial in ["emulator-5554", "emulator-5556"] {
        runner.responses["\(adb) -s \(serial) shell pm path \(DeviceProxySetup.helperPackage)"] = .success("package:/data/app/helper.apk")
    }
    let backup = NSTemporaryDirectory() + "deckhand-test-\(UUID().uuidString).json"
    let model = NetworkViewModel(runner: runner, systemProxy: SystemProxy(runner: runner, backupPath: backup),
                                 makeAuthority: { try makeAuthority() }, helperAPK: { "/helper.apk" },
                                 locateSDK: { AndroidSDK(root: "/sdk") })
    let first = Device(id: "A", name: "A", platform: .android, osVersion: "API 36", state: .running, serial: "emulator-5554")
    let second = Device(id: "B", name: "B", platform: .android, osVersion: "API 36", state: .running, serial: "emulator-5556")
    await model.start(routeMac: false, for: first)
    await model.start(routeMac: false, for: second)
    func reverse(_ serial: String) -> Int? {
        runner.commands.compactMap { command -> Int? in
            guard command.contains("-s \(serial) reverse tcp:\(DeviceProxySetup.devicePort) tcp:") else { return nil }
            return Int(command.components(separatedBy: "tcp:").last ?? "")
        }.last
    }
    let a = try #require(reverse("emulator-5554"))
    let b = try #require(reverse("emulator-5556"))
    #expect(a != b)
    #expect(a != model.port && b != model.port)
    await model.stop()
}

// MARK: Rules

private func ruleProxy(_ authority: CertificateAuthority, _ rules: [NetworkRule], recorder: FlowRecorder,
                       inspects: @escaping @Sendable (ClientInfo) -> Bool = { _ in true }) throws -> (ProxyServer, NetworkRuleSet) {
    let set = NetworkRuleSet(rules)
    var options = ProxyOptions()
    options.rules = set
    options.inspects = inspects
    return (try startProxy(authority, options: options, recorder: recorder), set)
}

@Test func aRuleAnswersWithoutAskingTheServerAndKeepsTheConnectionInStep() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let mock = MockResponse(status: 418, headers: [HTTPHeader("Content-Type", "application/json"), HTTPHeader("X-Mocked", "yes")],
                            body: Data(#"{"tea":true}"#.utf8))
    let (proxy, _) = try ruleProxy(authority, [NetworkRule(name: "teapot", method: "POST", pattern: "*/brew", action: .respond(mock))],
                                   recorder: recorder)
    defer { proxy.stop() }
    let client = session(proxyPort: proxy.port)

    var post = URLRequest(url: URL(string: "http://127.0.0.1:\(upstream.port)/brew")!)
    post.httpMethod = "POST"
    post.httpBody = Data(repeating: 0x61, count: 50_000)
    let (data, response) = try await client.data(for: post)
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 418)
    #expect(http.value(forHTTPHeaderField: "X-Mocked") == "yes")
    #expect(String(decoding: data, as: UTF8.self) == #"{"tea":true}"#)
    #expect(upstream.requestCount == 0)

    // the body that was not sent on was read, so the next request on the connection is understood
    let (_, other) = try await client.data(from: URL(string: "http://127.0.0.1:\(upstream.port)/other")!)
    #expect((other as? HTTPURLResponse)?.statusCode == 200)
    #expect(upstream.requestCount == 1)

    let flows = await recorder.waitForFlows(2)
    let mocked = try #require(flows.first { $0.path == "/brew" })
    #expect(mocked.ruleName == "teapot")
    #expect(mocked.state == .complete)
    #expect(mocked.status == 418)
    #expect(mocked.requestBodySize == 50_000)
    #expect(mocked.responseBody == Data(#"{"tea":true}"#.utf8))
    #expect(flows.first { $0.path == "/other" }?.ruleName == nil)
}

@Test func aBlockRuleFailsTheRequestAsADroppedConnectionDoes() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let (proxy, _) = try ruleProxy(authority, [NetworkRule(pattern: "127.0.0.1:\(upstream.port)/private/*", action: .block)], recorder: recorder)
    defer { proxy.stop() }
    await #expect(throws: (any Error).self) {
        _ = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:\(upstream.port)/private/x")!)
    }
    #expect(upstream.requestCount == 0)
    let flow = try #require(await recorder.waitForFlows(1).first)
    #expect(flow.state == .failed)
    #expect(flow.error?.contains("Blocked by the rule") == true)
}

@Test func aDelayRuleWaitsAndThenGoesToTheServer() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let (proxy, _) = try ruleProxy(authority, [NetworkRule(pattern: "*/slow", action: .delay(milliseconds: 400))], recorder: recorder)
    defer { proxy.stop() }
    let started = ContinuousClock.now
    let (_, response) = try await session(proxyPort: proxy.port).data(from: URL(string: "http://127.0.0.1:\(upstream.port)/slow")!)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(ContinuousClock.now - started >= .milliseconds(380))
    #expect(upstream.requestCount == 1)
    #expect(await recorder.waitForFlows(1).first?.ruleName != nil)
}

@Test func aMappedFileAnswersWithItsBytesAndTypeAndAMissingOneSaysSo() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let file = NSTemporaryDirectory() + "mapped-\(UUID().uuidString).json"
    try Data(#"{"local":1}"#.utf8).write(to: URL(fileURLWithPath: file))
    defer { try? FileManager.default.removeItem(atPath: file) }
    let recorder = FlowRecorder()
    let (proxy, _) = try ruleProxy(authority, [
        NetworkRule(pattern: "*/local", action: .mapLocal(path: file, status: 201)),
        NetworkRule(pattern: "*/gone", action: .mapLocal(path: file + ".missing", status: 200))
    ], recorder: recorder)
    defer { proxy.stop() }
    let client = session(proxyPort: proxy.port)
    let (data, response) = try await client.data(from: URL(string: "http://127.0.0.1:\(upstream.port)/local")!)
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 201)
    #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(String(decoding: data, as: UTF8.self) == #"{"local":1}"#)
    let (message, missing) = try await client.data(from: URL(string: "http://127.0.0.1:\(upstream.port)/gone")!)
    #expect((missing as? HTTPURLResponse)?.statusCode == 500)
    #expect(String(decoding: message, as: UTF8.self).contains("not there"))
    #expect(upstream.requestCount == 0)
}

@Test func rulesChangeWhileTheProxyRunsAndOtherClientsAreLeftAlone() async throws {
    let authority = try makeAuthority()
    defer { try? FileManager.default.removeItem(atPath: authority.directory) }
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let recorder = FlowRecorder()
    let (proxy, set) = try ruleProxy(authority, [], recorder: recorder)
    defer { proxy.stop() }
    let url = URL(string: "http://127.0.0.1:\(upstream.port)/x")!
    #expect(((try await session(proxyPort: proxy.port).data(from: url)).1 as? HTTPURLResponse)?.statusCode == 200)
    let rule = NetworkRule(pattern: "*/x", action: .respond(MockResponse(status: 503, body: Data("down".utf8))))
    set.rules = [rule]
    #expect(((try await session(proxyPort: proxy.port).data(from: url)).1 as? HTTPURLResponse)?.statusCode == 503)
    #expect(set.hits(of: rule.id) == 1)
    set.rules = [NetworkRule(isEnabled: false, pattern: "*/x", action: .block)]
    #expect(((try await session(proxyPort: proxy.port).data(from: url)).1 as? HTTPURLResponse)?.statusCode == 200)

    // a client that is only forwarded (an app on the Mac) is never answered by a rule
    let (second, secondSet) = try ruleProxy(authority, [NetworkRule(pattern: "*", action: .block)], recorder: FlowRecorder(), inspects: { _ in false })
    defer { second.stop() }
    #expect(((try await session(proxyPort: second.port).data(from: url)).1 as? HTTPURLResponse)?.statusCode == 200)
    #expect(secondSet.hits(of: secondSet.rules[0].id) == 0)
}

@Test func statusPhrasesAreTheUsualOnes() {
    #expect(MockResponse.reason(200) == "OK")
    #expect(MockResponse.reason(404) == "Not Found")
    #expect(MockResponse.reason(503) == "Service Unavailable")
    #expect(MockResponse(status: 418, body: Data("x".utf8)).bytes(forMethod: "GET").starts(with: Data("HTTP/1.1 418 ".utf8)))
}

@Test func aPatternIsAGlobOnTheAddress() {
    func matches(_ pattern: String, _ url: String, method: String? = nil, as requestMethod: String = "GET") -> Bool {
        NetworkRule(method: method, pattern: pattern, action: .block).matches(method: requestMethod, url: url)
    }
    #expect(matches("https://api.example.com/v1/*", "https://api.example.com/v1/users?page=2"))
    #expect(matches("api.example.com/v1/*", "https://api.example.com/v1/users"))
    #expect(matches("*.example.com/*", "https://cdn.example.com/a.png"))
    #expect(matches("*/login", "http://localhost:8080/login"))
    #expect(matches("HTTPS://API.example.com/*", "https://api.example.com/x"))
    #expect(!matches("https://api.example.com/v1/*", "https://api.example.com/v2/users"))
    #expect(!matches("https://api.example.com/*", "http://api.example.com/x"))
    #expect(!matches("api.example.com/v1", "https://api.example.com/v1/users"))
    #expect(matches("*/search?q=?", "https://x.com/search?q=a"))
    #expect(!matches("*/a.b", "https://x.com/aXb"))
    #expect(matches("*", "https://x.com", method: "POST", as: "post"))
    #expect(!matches("*", "https://x.com", method: "POST", as: "GET"))
    #expect(!NetworkRule(isEnabled: false, pattern: "*", action: .block).matches(method: "GET", url: "https://x.com"))
}

@MainActor
@Test func aRequestCanBeSentAgainAsItWasOrChanged() async throws {
    let upstream = UpstreamServer(handler: jsonHandler)
    try upstream.start()
    defer { upstream.stop() }
    let model = NetworkViewModel(runner: MockShellRunner(), locateSDK: { nil })
    var original = HTTPFlow(id: 1, scheme: "http", host: "127.0.0.1", port: upstream.port, method: "GET", path: "/first")
    original.requestHeaders = [HTTPHeader("Accept", "text/plain"), HTTPHeader("Content-Length", "99"), HTTPHeader("Host", "ignored")]
    let same = await model.repeatRequest(original)
    #expect(same.state == .complete)
    #expect(same.status == 200)
    #expect(same.client.app == "Deckhand (repeat)")
    #expect(String(decoding: same.responseBody, as: UTF8.self).contains(#""path":"/first""#))
    #expect(same.id != original.id)

    let changed = await model.repeatRequest(original, method: "post", url: "http://127.0.0.1:\(upstream.port)/second?x=1",
                                            headers: [HTTPHeader("X-Edit", "1")], body: Data("abc".utf8))
    #expect(changed.method == "POST")
    #expect(changed.path == "/second?x=1")
    #expect(changed.requestHeaders == [HTTPHeader("X-Edit", "1")])
    #expect(String(decoding: changed.responseBody, as: UTF8.self) == #"{"path":"/second?x=1","method":"POST","received":3}"#)
    #expect(upstream.requestCount == 2)

    let broken = await model.repeatRequest(original, url: "not an address")
    #expect(broken.state == .failed)
    let refused = await model.repeatRequest(original, url: "http://127.0.0.1:1/")
    #expect(refused.state == .failed)
    #expect(refused.error?.isEmpty == false)
}

@MainActor
@Test func rulesAreKeptBetweenLaunches() {
    let suite = "deckhand-rules-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = NetworkViewModel(runner: MockShellRunner(), defaults: defaults, locateSDK: { nil })
    let rule = NetworkRule(name: "slow login", method: "POST", pattern: "*/login", action: .respond(MockResponse(status: 500, body: Data("x".utf8))))
    first.addRule(rule)
    first.addRule(NetworkRule(pattern: "*/b", action: .delay(milliseconds: 50)))
    var edited = rule
    edited.isEnabled = false
    first.updateRule(edited)
    let second = NetworkViewModel(runner: MockShellRunner(), defaults: defaults, locateSDK: { nil })
    #expect(second.rules.map(\.pattern) == ["*/login", "*/b"])
    #expect(second.rules[0].isEnabled == false)
    #expect(second.ruleSet.rules == second.rules)
    second.removeRule(id: rule.id)
    #expect(second.rules.count == 1)
    second.removeAllRules()
    #expect(NetworkViewModel(runner: MockShellRunner(), defaults: defaults, locateSDK: { nil }).rules.isEmpty)
}
