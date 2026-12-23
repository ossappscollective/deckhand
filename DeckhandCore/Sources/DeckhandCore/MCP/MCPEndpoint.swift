import Foundation
import Security

/// The secret a client sends to be let in: 32 random bytes in hex.
public enum MCPToken {
    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            // never hand out a token that is not random
            return (0..<4).map { _ in UUID().uuidString.replacingOccurrences(of: "-", with: "") }.joined().lowercased().prefix(64).description
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// The HTTP face of the MCP server (the "Streamable HTTP" transport, answering every request with plain JSON): one URL,
/// POST only, and a bearer token. Local web pages must not be able to drive the devices, so the Host and Origin of a
/// request have to be this Mac's loopback too (a page on another site that resolves its name to 127.0.0.1 sends its own).
public struct MCPEndpoint: Sendable {
    public static let path = "/mcp"

    /// The second URL, for `deckhand flow run`: POST a JSON request, get the table of the flows as text (HTTP 200 when every flow
    /// passed, 422 when one failed).
    public static let flowPath = "/flow/run"

    private let server: MCPServer
    private let token: @Sendable () -> String
    private let flows: (@Sendable (Data) async -> (text: String, passed: Bool))?
    /// Why what an assistant asks is refused now (paused, read-only), or nil.
    private let refusal: @Sendable () -> String?

    public init(server: MCPServer, token: @escaping @Sendable () -> String,
                flows: (@Sendable (Data) async -> (text: String, passed: Bool))? = nil, refusal: @escaping @Sendable () -> String? = { nil }) {
        self.server = server
        self.token = token
        self.flows = flows
        self.refusal = refusal
    }

    public func handle(_ request: LocalHTTPRequest) async -> LocalHTTPResponse {
        if request.path == Self.flowPath, let flows {
            guard isLocal(host: request.headers.value(for: "Host")), request.headers.value(for: "Origin") == nil else {
                return .text("Unexpected Host or Origin", status: 403)
            }
            guard isAuthorized(request.headers.value(for: "Authorization")) else {
                return .text("Send the token from Deckhand's settings as “Authorization: Bearer <token>”", status: 401,
                             headers: [HTTPHeader("WWW-Authenticate", "Bearer")])
            }
            guard request.method == "POST" else { return .text("Use POST", status: 405, headers: [HTTPHeader("Allow", "POST")]) }
            if let reason = refusal() { return .text(reason, status: 403) }
            let outcome = await flows(request.body)
            return .text(outcome.text + "\n", status: outcome.passed ? 200 : 422)
        }
        guard request.path == Self.path || request.path.hasPrefix(Self.path + "?") else {
            return .text("Not found. The MCP endpoint is \(Self.path)", status: 404)
        }
        guard isLocal(host: request.headers.value(for: "Host")) else { return .text("Unexpected Host", status: 403) }
        if let origin = request.headers.value(for: "Origin"), !isLocal(origin: origin) {
            return .text("Unexpected Origin", status: 403)
        }
        guard isAuthorized(request.headers.value(for: "Authorization")) else {
            return .text("Send the token from Deckhand's settings as “Authorization: Bearer <token>”", status: 401,
                         headers: [HTTPHeader("WWW-Authenticate", "Bearer")])
        }
        guard request.method == "POST" else {
            return .text("Use POST", status: 405, headers: [HTTPHeader("Allow", "POST")])
        }
        guard let answer = await server.handle(request.body) else { return LocalHTTPResponse(status: 202) }
        return .json(answer)
    }

    private func isAuthorized(_ header: String?) -> Bool {
        let expected = token()
        guard !expected.isEmpty, let header, header.lowercased().hasPrefix("bearer ") else { return false }
        return Self.constantTimeEqual(String(header.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces), expected)
    }

    private func isLocal(host: String?) -> Bool {
        guard let host else { return false }
        return Self.loopbackNames.contains(HTTPProtocol.splitAuthority(host, defaultPort: 80).host.lowercased())
    }

    private func isLocal(origin: String) -> Bool {
        guard let host = URL(string: origin)?.host?.lowercased() else { return false }
        return Self.loopbackNames.contains(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    private static let loopbackNames: Set<String> = ["127.0.0.1", "localhost", "::1"]

    static func constantTimeEqual(_ first: String, _ second: String) -> Bool {
        let (a, b) = (Array(first.utf8), Array(second.utf8))
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
