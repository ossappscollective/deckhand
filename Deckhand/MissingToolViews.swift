import AppKit
import DeckhandCore
import SwiftUI

/// What to do about an open source program Deckhand can use but does not find, or finds too old for something: where it lives and how
/// to install or update it. `update` says what the newer one does that this one does not.
struct MissingToolPopover: View {
    let tool: OptionalTool
    var update: String?
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    private var command: String { update == nil ? tool.installCommand : tool.upgradeCommand }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(update == nil ? "\(tool.displayName) is not installed" : "\(tool.displayName) can do more", systemImage: "shippingbox")
                .font(.system(size: 13, weight: .semibold))
            Text(update ?? tool.benefit)
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(command)
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                .controlSize(.small)
            }
            Button { openURL(tool.homepage) } label: {
                Label("Open the \(tool.displayName) project", systemImage: "arrow.up.right.square")
            }
            .controlSize(.small)
            Text(update == nil ? "Then start the mirror again, or reopen this panel." : "Then start the mirror again. Settings › Tools has this for every program, and runs it in a terminal.")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }
}

/// A button that opens the install help for `tool`.
struct InstallToolButton: View {
    let tool: OptionalTool
    var title: String?
    @State private var shown = false

    var body: some View {
        Button(title ?? "Install \(tool.displayName)…") { shown = true }
            .controlSize(.small)
            .popover(isPresented: $shown, arrowEdge: .top) { MissingToolPopover(tool: tool) }
    }
}

/// A tool's help in a popover, as an install or as an update.
struct ToolHelp: Identifiable {
    let tool: OptionalTool
    var update: String?
    var id: String { "\(tool.id)\(update == nil ? "" : "-update")" }
}
