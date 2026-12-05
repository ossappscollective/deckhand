import Foundation
import UniformTypeIdentifiers

/// What a request gets back from a rule instead of from the server.
public struct MockResponse: Equatable, Sendable, Codable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: Data

    public init(status: Int = 200, headers: [HTTPHeader] = [HTTPHeader("Content-Type", "application/json")], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// The bytes that go to the client: a status line, the headers, the length of the body and the body.
    func bytes(forMethod method: String) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for header in headers where !["content-length", "transfer-encoding", "connection"].contains(header.name.lowercased()) {
            text += "\(header.name): \(header.value)\r\n"
        }
        text += "Content-Length: \(body.count)\r\nX-Deckhand-Rule: mocked\r\n\r\n"
        return Data(text.utf8) + (method == "HEAD" ? Data() : body)
    }

    /// The phrase of a status line: the usual ones as written, others from the system's own words.
    public static func reason(_ status: Int) -> String {
        let usual: [Int: String] = [
            200: "OK", 201: "Created", 202: "Accepted", 204: "No Content", 206: "Partial Content", 301: "Moved Permanently",
            302: "Found", 304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect", 400: "Bad Request",
            401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 408: "Request Timeout",
            409: "Conflict", 410: "Gone", 422: "Unprocessable Entity", 429: "Too Many Requests", 500: "Internal Server Error",
            501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout"
        ]
        return usual[status] ?? HTTPURLResponse.localizedString(forStatusCode: status).capitalized
    }
}

/// A rule of the proxy: requests that match are answered, blocked or slowed down instead of going to the server as they are.
public struct NetworkRule: Identifiable, Equatable, Sendable, Codable {
    public enum Action: Equatable, Sendable, Codable {
        /// Answers with this, without asking the server.
        case respond(MockResponse)
        /// Answers with a file on this Mac.
        case mapLocal(path: String, status: Int)
        /// Fails as a dropped connection does.
        case block
        /// Waits, then goes to the server as it is.
        case delay(milliseconds: Int)
    }

    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    /// Only this method; any when nil.
    public var method: String?
    /// The address, with `*` for any text: `https://api.example.com/v1/*`. Without a scheme it is matched against the host
    /// and what follows it.
    public var pattern: String
    public var action: Action

    public init(id: UUID = UUID(), name: String = "", isEnabled: Bool = true, method: String? = nil, pattern: String, action: Action) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method?.uppercased()
        self.pattern = pattern
        self.action = action
    }

    /// What a person reads in a list of rules.
    public var title: String { name.isEmpty ? "\(method.map { $0 + " " } ?? "")\(pattern)" : name }

    public var actionSummary: String {
        switch action {
        case .respond(let response): "Respond \(response.status) with \(response.body.count) bytes"
        case .mapLocal(let path, let status): "Respond \(status) with \((path as NSString).lastPathComponent)"
        case .block: "Block"
        case .delay(let milliseconds): "Delay \(milliseconds) ms"
        }
    }

    public func matches(method requestMethod: String, url: String) -> Bool {
        guard isEnabled else { return false }
        if let method, method != requestMethod.uppercased() { return false }
        let subject = pattern.contains("://") ? url : url.replacing(/^[A-Za-z][A-Za-z0-9+.-]*:\/\//, with: "")
        return Self.glob(pattern, matches: subject)
    }

    /// `*` stands for any text, a `?` for one character; the rest is as written, and case does not matter.
    static func glob(_ pattern: String, matches text: String) -> Bool {
        var expression = "^"
        for character in pattern {
            switch character {
            case "*": expression += ".*"
            case "?": expression += "."
            default: expression += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        guard let regex = try? NSRegularExpression(pattern: expression + "$", options: [.caseInsensitive]) else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The answer for a mapped file: its bytes, typed by its extension. A file that is not there is a 500 that says so.
    func localResponse(path: String, status: Int) -> MockResponse {
        guard let data = FileManager.default.contents(atPath: path) else {
            return MockResponse(status: 500, headers: [HTTPHeader("Content-Type", "text/plain; charset=utf-8")],
                                body: Data("Deckhand: the file of this rule is not there: \(path)".utf8))
        }
        let type = UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return MockResponse(status: status, headers: [HTTPHeader("Content-Type", type)], body: data)
    }
}

/// The rules the proxy asks about each request. They change while the proxy runs.
public final class NetworkRuleSet: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [NetworkRule] = []
    private var hitCounts: [UUID: Int] = [:]

    public init(_ rules: [NetworkRule] = []) {
        stored = rules
    }

    public var rules: [NetworkRule] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// How many requests the rule answered or changed.
    public func hits(of id: UUID) -> Int { lock.withLock { hitCounts[id] ?? 0 } }

    /// The first rule that applies, counted as used.
    func match(method: String, url: String) -> NetworkRule? {
        lock.withLock {
            guard let rule = stored.first(where: { $0.matches(method: method, url: url) }) else { return nil }
            hitCounts[rule.id, default: 0] += 1
            return rule
        }
    }
}
