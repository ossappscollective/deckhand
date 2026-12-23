import Foundation
import Testing
@testable import DeckhandCore

private func endpoint(token: String = "secret") -> MCPEndpoint {
    let server = MCPServer(name: "deckhand", version: "1", tools: [])
    return MCPEndpoint(server: server, token: { token })
}

private let ping = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)

private func post(_ body: Data = ping, path: String = "/mcp", host: String = "127.0.0.1:8765", token: String? = "secret",
                  origin: String? = nil) -> LocalHTTPRequest {
    var headers = [HTTPHeader("Host", host)]
    if let token { headers.append(HTTPHeader("Authorization", "Bearer \(token)")) }
    if let origin { headers.append(HTTPHeader("Origin", origin)) }
    return LocalHTTPRequest(method: "POST", path: path, headers: headers, body: body)
}

@Suite("MCP endpoint")
struct MCPEndpointTests {
    @Test("a request with the token is answered with JSON")
    func accepted() async throws {
        let response = await endpoint().handle(post())
        #expect(response.status == 200)
        #expect(response.headers.value(for: "Content-Type") == "application/json")
        #expect(try JSONDecoder().decode(JSONValue.self, from: response.body)["id"] == .int(1))
    }

    @Test("no token, a wrong token and an empty token are all refused")
    func authorization() async {
        #expect(await endpoint().handle(post(token: nil)).status == 401)
        #expect(await endpoint().handle(post(token: "wrong")).status == 401)
        #expect(await endpoint(token: "").handle(post(token: "")).status == 401)
        let refused = await endpoint().handle(post(token: nil))
        #expect(refused.headers.value(for: "WWW-Authenticate") == "Bearer")
    }

    @Test("the scheme word may be in any case")
    func scheme() async {
        var request = post(token: nil)
        request.headers.append(HTTPHeader("Authorization", "bearer secret"))
        #expect(await endpoint().handle(request).status == 200)
    }

    @Test("a page on another site cannot reach it, even with the right token")
    func rebinding() async {
        #expect(await endpoint().handle(post(host: "evil.example:8765")).status == 403)
        #expect(await endpoint().handle(post(origin: "https://evil.example")).status == 403)
        #expect(await endpoint().handle(post(origin: "http://localhost:3000")).status == 200)
        #expect(await endpoint().handle(post(host: "localhost:8765")).status == 200)
        #expect(await endpoint().handle(post(host: "[::1]:8765")).status == 200)
    }

    @Test("only POST to /mcp")
    func routes() async {
        var get = post()
        get.method = "GET"
        let refused = await endpoint().handle(get)
        #expect(refused.status == 405)
        #expect(refused.headers.value(for: "Allow") == "POST")
        #expect(await endpoint().handle(post(path: "/other")).status == 404)
        #expect(await endpoint().handle(post(path: "/mcp?x=1")).status == 200)
    }

    @Test("a notification is accepted without an answer")
    func notification() async {
        let note = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        let response = await endpoint().handle(post(note))
        #expect(response.status == 202)
        #expect(response.body.isEmpty)
    }

    @Test("a generated token is 64 hex digits and never the same twice")
    func generated() {
        let token = MCPToken.generate()
        #expect(token.count == 64)
        #expect(token.allSatisfy { $0.isHexDigit })
        #expect(token != MCPToken.generate())
    }

    @Test("tokens are compared whole")
    func comparison() {
        #expect(MCPEndpoint.constantTimeEqual("abc", "abc"))
        #expect(!MCPEndpoint.constantTimeEqual("abc", "abd"))
        #expect(!MCPEndpoint.constantTimeEqual("abc", "abcd"))
    }
}

@Suite("Local HTTP server")
struct LocalHTTPServerTests {
    @Test("it answers over a real socket, on the loopback only, and keeps the connection")
    func serves() async throws {
        let server = LocalHTTPServer(port: 0) { request in
            .text("\(request.method) \(request.path) \(request.body.count)", status: 200)
        }
        let port = try server.start()
        defer { server.stop() }
        #expect(port > 0)
        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/x")!)
        request.httpMethod = "POST"
        request.httpBody = Data("hello".utf8)
        for _ in 0..<3 {
            let (data, response) = try await session.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "POST /x 5")
        }
    }

    @Test("a body over the limit is refused")
    func tooLarge() async throws {
        let server = LocalHTTPServer(port: 0, maxBody: 10) { _ in .text("ok", status: 200) }
        let port = try server.start()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.httpMethod = "POST"
        request.httpBody = Data(count: 100)
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 413)
    }

    @Test("a port that is taken says so, and stop frees it")
    func port() throws {
        let first = LocalHTTPServer(port: 0) { _ in .text("", status: 200) }
        let port = try first.start()
        let second = LocalHTTPServer(port: port) { _ in .text("", status: 200) }
        #expect(throws: LocalHTTPServerError.self) { try second.start() }
        first.stop()
        #expect(!first.isRunning)
    }

    @Test("an MCP client can talk to it end to end")
    func endToEnd() async throws {
        let mcp = MCPServer(name: "deckhand", version: "1", tools: [
            MCPTool(name: "echo", description: "", properties: ["text": Schema.string("")]) { .text(try $0.string("text")) }
        ])
        let endpoint = MCPEndpoint(server: mcp, token: { "t0k3n" })
        let server = LocalHTTPServer(port: 0) { await endpoint.handle($0) }
        let port = try server.start()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("Bearer t0k3n", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{"text":"yo"}}}"#.utf8)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let answer = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(answer["result"]?["content"]?.array?.first?["text"] == "yo")
    }
}

@Suite("Flow endpoint")
struct FlowEndpointTests {
    private func flowEndpoint(passes: Bool = true, refusal: String? = nil) -> MCPEndpoint {
        MCPEndpoint(server: MCPServer(name: "deckhand", version: "1", tools: []), token: { "secret" },
                    flows: { body in (String(decoding: body, as: UTF8.self), passes) }, refusal: { refusal })
    }

    @Test("a flow run with the token is answered with the table, 200 when it passed and 422 when it did not")
    func answers() async {
        let passed = await flowEndpoint().handle(post(Data(#"{"path":"/f"}"#.utf8), path: "/flow/run"))
        #expect(passed.status == 200)
        #expect(String(decoding: passed.body, as: UTF8.self) == "{\"path\":\"/f\"}\n")
        #expect(await flowEndpoint(passes: false).handle(post(path: "/flow/run")).status == 422)
    }

    @Test("it wants the token, this Mac's own Host, no Origin, a POST, and an assistant that is not paused")
    func refuses() async {
        let endpoint = flowEndpoint()
        #expect(await endpoint.handle(post(path: "/flow/run", token: nil)).status == 401)
        #expect(await endpoint.handle(post(path: "/flow/run", token: "wrong")).status == 401)
        #expect(await endpoint.handle(post(path: "/flow/run", host: "evil.example")).status == 403)
        #expect(await endpoint.handle(post(path: "/flow/run", origin: "http://localhost:3000")).status == 403)
        var get = post(path: "/flow/run")
        get.method = "GET"
        #expect(await endpoint.handle(get).status == 405)
        #expect(await flowEndpoint(refusal: "AI is paused in Deckhand").handle(post(path: "/flow/run")).status == 403)
    }

    @Test("without a flow runner the path does not exist")
    func notThere() async {
        #expect(await endpoint().handle(post(path: "/flow/run")).status == 404)
    }
}
