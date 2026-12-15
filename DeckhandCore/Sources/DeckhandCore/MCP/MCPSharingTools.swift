import Foundation

extension DeckhandMCP {
    func sharingTools() -> [MCPTool] {
        [
            MCPTool(name: "received_from_devices",
                    description: "What devices shared to this Mac, newest first (the last 20 since Deckhand started): the text, or the path "
                        + "of the file saved on this Mac. A person shares from the Share sheet (“Deckhand (Mac)” on Android, Deckhand on "
                        + "a simulator); an agent can do it on Android with share_to_app, app com.deckhand.helper. Needs “Share with "
                        + "Mac” in Settings.",
                    properties: ["limit": Schema.integer("Most items to list. Default 20.")], readOnly: true) { arguments in
                let limit = max(1, try arguments.optionalInt("limit") ?? 20)
                let items = await Array((sharing?.history ?? []).prefix(limit))
                guard !items.isEmpty else {
                    return .text("Nothing has been shared to this Mac since Deckhand started. Sharing from devices needs “Share with Mac” in Settings.")
                }
                let formatter = ISO8601DateFormatter()
                let lines = items.map { item -> String in
                    let head = "\(formatter.string(from: item.date))  \(item.deviceName)  "
                    if let path = item.path { return head + "file \(path)" }
                    return head + "text: " + (item.text ?? item.summary)
                }
                return .text(lines.joined(separator: "\n"))
            },
            MCPTool(name: "shared_folders",
                    description: "The Mac folders that devices can open, read-only, in the file picker of every app (Settings › Share with "
                        + "Mac). A file put in one of them (with a file tool) shows up on the devices; send_file copies one onto a device "
                        + "instead.",
                    readOnly: true) { _ in
                let folders = sharedFolders()
                guard !folders.isEmpty else { return .text("No folder is shared. The person adds one in Settings › Share with Mac.") }
                return .text(folders.map(\.path).joined(separator: "\n"))
            }
        ]
    }
}
