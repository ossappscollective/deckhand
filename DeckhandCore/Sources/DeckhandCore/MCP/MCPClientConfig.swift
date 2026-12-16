import Foundation

/// The AI assistants that can be pointed at Deckhand's MCP server, each with the line or the file entry it takes and where that goes.
public enum MCPClient: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, codex, openCode, gemini, cursor, vsCode, claudeDesktop

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .openCode: "opencode"
        case .gemini: "Gemini CLI"
        case .cursor: "Cursor"
        case .vsCode: "VS Code (Copilot)"
        case .claudeDesktop: "Claude Desktop"
        }
    }

    /// Where the snippet goes.
    public var note: String {
        switch self {
        case .claudeCode: "Run it in a terminal. `--scope user` makes Deckhand available in every project; leave it out (or use `--scope project`) to keep it to one."
        case .codex: "Add it to ~/.codex/config.toml."
        case .openCode: "Add it to opencode.json in the project, or to ~/.config/opencode/opencode.json for every project."
        case .gemini: "Run it in a terminal. `--scope user` makes Deckhand available in every project."
        case .cursor: "Add it to ~/.cursor/mcp.json (every project) or .cursor/mcp.json (one project)."
        case .vsCode: "Add it to .vscode/mcp.json, or run “MCP: Open User Configuration” for every workspace."
        case .claudeDesktop: "Claude Desktop speaks stdio only: mcp-remote (it needs Node) carries it. Add it to claude_desktop_config.json."
        }
    }

    /// The text to paste. `token` is what the request says as its bearer token; the settings show a placeholder and copy the real one.
    public func snippet(endpoint: String, token: String) -> String {
        switch self {
        case .claudeCode:
            return "claude mcp add --scope user --transport http deckhand \(endpoint) --header \"Authorization: Bearer \(token)\""
        case .codex:
            return """
                [mcp_servers.deckhand]
                url = "\(endpoint)"
                http_headers = { Authorization = "Bearer \(token)" }
                """
        case .openCode:
            return """
                {
                  "$schema": "https://opencode.ai/config.json",
                  "mcp": {
                    "deckhand": {
                      "type": "remote",
                      "url": "\(endpoint)",
                      "enabled": true,
                      "headers": { "Authorization": "Bearer \(token)" }
                    }
                  }
                }
                """
        case .gemini:
            return "gemini mcp add --scope user --transport http --header \"Authorization: Bearer \(token)\" deckhand \(endpoint)"
        case .cursor:
            return """
                {
                  "mcpServers": {
                    "deckhand": {
                      "url": "\(endpoint)",
                      "headers": { "Authorization": "Bearer \(token)" }
                    }
                  }
                }
                """
        case .vsCode:
            return """
                {
                  "servers": {
                    "deckhand": {
                      "type": "http",
                      "url": "\(endpoint)",
                      "headers": { "Authorization": "Bearer \(token)" }
                    }
                  }
                }
                """
        case .claudeDesktop:
            return """
                {
                  "mcpServers": {
                    "deckhand": {
                      "command": "npx",
                      "args": ["-y", "mcp-remote", "\(endpoint)", "--header", "Authorization: Bearer \(token)"]
                    }
                  }
                }
                """
        }
    }
}
