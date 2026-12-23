import AppKit
import DeckhandCore
import Observation

/// Runs the MCP server while Settings says so: the AI assistants of the user drive the devices through it.
@MainActor
@Observable
final class MCPController {
    enum State: Equatable {
        case off
        case running(port: Int)
        case failed(String)
    }

    /// The server reads the token on its own threads.
    private final class TokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String
        init(_ value: String) { stored = value }
        var value: String {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// What the AI may do, and what it did.
    let policy: MCPPolicy
    let log = MCPActivityLog()

    private(set) var state: State = .off
    private(set) var token: String
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Preferences.mcpEnabledKey)
            apply()
        }
    }
    /// Nothing the AI asks runs, until it is turned off again. Not kept: a new launch starts with it off.
    var isPaused = false {
        didSet { policy.paused = isPaused }
    }
    /// The AI may look and not change anything.
    var isReadOnly: Bool {
        didSet {
            policy.readOnly = isReadOnly
            defaults.set(isReadOnly, forKey: Preferences.mcpReadOnlyKey)
        }
    }
    /// The AI may erase, uninstall, clear data and run a shell.
    var allowsDestructive: Bool {
        didSet {
            policy.allowsDestructive = allowsDestructive
            defaults.set(allowsDestructive, forKey: Preferences.mcpAllowDestructiveKey)
        }
    }
    var port: Int {
        didSet {
            guard port != oldValue else { return }
            defaults.set(port, forKey: Preferences.mcpPortKey)
            if isEnabled { apply() }
        }
    }

    private let defaults: UserDefaults
    private let tokenBox: TokenBox
    private var mcp: DeckhandMCP?
    private var server: LocalHTTPServer?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Preferences.mcpTokenKey) ?? ""
        let token = stored.isEmpty ? MCPToken.generate() : stored
        if stored.isEmpty { defaults.set(token, forKey: Preferences.mcpTokenKey) }
        self.token = token
        tokenBox = TokenBox(token)
        isEnabled = defaults.bool(forKey: Preferences.mcpEnabledKey)
        let readOnly = defaults.bool(forKey: Preferences.mcpReadOnlyKey)
        let allowsDestructive = defaults.object(forKey: Preferences.mcpAllowDestructiveKey) as? Bool ?? true
        isReadOnly = readOnly
        self.allowsDestructive = allowsDestructive
        policy = MCPPolicy(readOnly: readOnly, allowsDestructive: allowsDestructive)
        let savedPort = defaults.integer(forKey: Preferences.mcpPortKey)
        port = savedPort > 0 ? savedPort : 8765
    }

    var endpoint: String { "http://127.0.0.1:\(port)\(MCPEndpoint.path)" }

    /// What to paste into `client` to connect it, with the real token.
    func snippet(for client: MCPClient) -> String { client.snippet(endpoint: endpoint, token: token) }

    /// The same with a placeholder for the token, to show on the screen.
    func preview(for client: MCPClient) -> String { client.snippet(endpoint: endpoint, token: "<token>") }

    /// Gives the server what it drives. The app calls it once its models exist.
    func attach(_ mcp: DeckhandMCP) {
        self.mcp = mcp
        apply()
    }

    func regenerateToken() {
        token = MCPToken.generate()
        tokenBox.value = token
        defaults.set(token, forKey: Preferences.mcpTokenKey)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Makes the server match the setting: running when on, closed when off.
    private func apply() {
        server?.stop()
        server = nil
        guard isEnabled, let mcp else {
            mcp?.shutdown()
            state = .off
            return
        }
        let gate = MCPActivityGate(policy: policy, log: log)
        let policy = policy
        let endpoint = MCPEndpoint(server: mcp.makeServer(version: Self.version, gate: gate), token: { [tokenBox] in tokenBox.value },
                                   flows: mcp.flowRunner(),
                                   refusal: { policy.paused ? "AI is paused in Deckhand" : policy.readOnly ? "Deckhand is read-only: flows change the app" : nil })
        let server = LocalHTTPServer(port: port) { await endpoint.handle($0) }
        do {
            state = .running(port: try server.start())
            self.server = server
        } catch {
            state = .failed(String(describing: error))
        }
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
