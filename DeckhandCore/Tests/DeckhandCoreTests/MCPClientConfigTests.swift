import Testing
@testable import DeckhandCore

@Suite struct MCPClientConfigTests {
    private let endpoint = "http://127.0.0.1:8765/mcp"

    @Test func claudeCodeIsAddedForEveryProject() {
        let line = MCPClient.claudeCode.snippet(endpoint: endpoint, token: "T")
        #expect(line == "claude mcp add --scope user --transport http deckhand \(endpoint) --header \"Authorization: Bearer T\"")
    }

    @Test func everyAssistantGetsTheAddressAndTheToken() {
        for client in MCPClient.allCases {
            let snippet = client.snippet(endpoint: endpoint, token: "SECRET")
            #expect(snippet.contains(endpoint), "\(client.title)")
            #expect(snippet.contains("Bearer SECRET") || snippet.contains("Bearer SECRET\""), "\(client.title)")
            #expect(!client.note.isEmpty)
        }
    }

    @Test func eachAssistantSpeaksItsOwnDialect() {
        #expect(MCPClient.codex.snippet(endpoint: endpoint, token: "T").contains("[mcp_servers.deckhand]"))
        #expect(MCPClient.openCode.snippet(endpoint: endpoint, token: "T").contains("\"type\": \"remote\""))
        #expect(MCPClient.gemini.snippet(endpoint: endpoint, token: "T").hasPrefix("gemini mcp add --scope user"))
        #expect(MCPClient.vsCode.snippet(endpoint: endpoint, token: "T").contains("\"servers\""))
        #expect(MCPClient.claudeDesktop.snippet(endpoint: endpoint, token: "T").contains("mcp-remote"))
    }
}
