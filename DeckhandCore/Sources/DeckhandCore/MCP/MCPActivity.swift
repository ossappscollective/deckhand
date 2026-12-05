import Foundation
import Observation

/// One call an AI made.
public struct MCPCall: Identifiable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case running
        case succeeded
        case failed(String)
        /// Not run: the person using Deckhand has paused the AI or limited it.
        case refused(String)
    }

    public let id: Int
    public let time: Date
    public let tool: String
    public let summary: String
    public var outcome: Outcome
    public var duration: TimeInterval?
}

/// What the AI is allowed to do. It is the person's, set in Deckhand and read by every call.
public final class MCPPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPaused = false
    private var storedReadOnly: Bool
    private var storedAllowsDestructive: Bool

    public init(readOnly: Bool = false, allowsDestructive: Bool = true) {
        storedReadOnly = readOnly
        storedAllowsDestructive = allowsDestructive
    }

    /// Nothing runs: not even a look at the screen.
    public var paused: Bool {
        get { lock.withLock { storedPaused } }
        set { lock.withLock { storedPaused = newValue } }
    }

    /// Only what changes nothing runs: screenshots, trees, logs.
    public var readOnly: Bool {
        get { lock.withLock { storedReadOnly } }
        set { lock.withLock { storedReadOnly = newValue } }
    }

    /// Erase, uninstall, clear data, a shell: what cannot be undone.
    public var allowsDestructive: Bool {
        get { lock.withLock { storedAllowsDestructive } }
        set { lock.withLock { storedAllowsDestructive = newValue } }
    }

    /// Why the tool may not run now, or nil.
    func refusal(for tool: MCPTool) -> String? {
        if paused { return "The person using Deckhand has paused AI control. Wait, or ask them to resume it." }
        if readOnly, !tool.readOnly { return "Deckhand is set to read-only for AI: “\(tool.name)” changes things, so it did not run." }
        if !allowsDestructive, tool.destructive { return "Destructive tools are switched off for AI in Deckhand: “\(tool.name)” did not run." }
        return nil
    }
}

/// Said by the server before and after each tool call.
public enum MCPGateDecision: Sendable {
    case run(token: Int)
    case refuse(String, token: Int)
}

public protocol MCPGate: Sendable {
    func begin(_ tool: MCPTool, _ arguments: MCPArguments) async -> MCPGateDecision
    func finished(_ token: Int, _ result: MCPToolResult) async
}

/// What the AI did, newest last, for the panel that shows it.
@MainActor
@Observable
public final class MCPActivityLog {
    public private(set) var calls: [MCPCall] = []
    private var nextId = 0
    private let limit: Int

    public init(limit: Int = 300) {
        self.limit = limit
    }

    func begin(tool: String, summary: String, refusal: String?) -> Int {
        nextId += 1
        calls.append(MCPCall(id: nextId, time: Date(), tool: tool, summary: summary,
                             outcome: refusal.map(MCPCall.Outcome.refused) ?? .running))
        if calls.count > limit { calls.removeFirst(calls.count - limit) }
        return nextId
    }

    func finish(_ id: Int, _ result: MCPToolResult) {
        guard let index = calls.firstIndex(where: { $0.id == id }) else { return }
        calls[index].duration = Date().timeIntervalSince(calls[index].time)
        if case .refused = calls[index].outcome { return }
        let text = result.content.compactMap { content -> String? in
            if case .text(let text) = content { return text }
            return nil
        }.first ?? ""
        calls[index].outcome = result.isError ? .failed(String(text.prefix(300))) : .succeeded
    }

    public func clear() {
        calls.removeAll { $0.outcome != .running }
    }
}

/// The server's gate: keeps to the person's policy and writes down what was asked.
public struct MCPActivityGate: MCPGate {
    let policy: MCPPolicy
    let log: MCPActivityLog

    public init(policy: MCPPolicy, log: MCPActivityLog) {
        self.policy = policy
        self.log = log
    }

    public func begin(_ tool: MCPTool, _ arguments: MCPArguments) async -> MCPGateDecision {
        let refusal = policy.refusal(for: tool)
        let token = await log.begin(tool: tool.name, summary: Self.summary(of: arguments), refusal: refusal)
        return refusal.map { .refuse($0, token: token) } ?? .run(token: token)
    }

    public func finished(_ token: Int, _ result: MCPToolResult) async {
        await log.finish(token, result)
    }

    /// `device=iPhone 16, key=home`: what a person reads to see what was asked, with long values cut.
    static func summary(of arguments: MCPArguments) -> String {
        arguments.values.sorted { $0.key == "device" ? true : ($1.key == "device" ? false : $0.key < $1.key) }.map { key, value in
            let text: String
            switch value {
            case .string(let string): text = string.count > 40 ? String(string.prefix(40)) + "…" : string
            case .null: text = "null"
            default: text = value.text
            }
            return "\(key)=\(text)"
        }.joined(separator: ", ")
    }
}
