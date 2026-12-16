import AppKit
import DeckhandCore
import SwiftUI

/// Settings › Tools: each open source program Deckhand uses, whether it is on this Mac, whether it is recent enough, and how to get it.
struct ToolsSettingsView: View {
    @State private var model = ToolSetupModel()
    @AppStorage(Preferences.terminalAppKey) private var terminalId = "terminal"
    @AppStorage(Preferences.terminalCustomAppKey) private var terminalCustomName = ""
    /// The places the user pointed at, to redraw the rows when one changes.
    @State private var customPaths: [OptionalTool: String] = Dictionary(
        uniqueKeysWithValues: OptionalTool.allCases.compactMap { tool in tool.customPath.map { (tool, $0) } })

    var body: some View {
        Form {
            Section {
                ForEach(OptionalTool.allCases) { tool in
                    row(for: model.status(of: tool) ?? ToolStatus(tool: tool, path: nil, version: nil), loaded: !model.statuses.isEmpty)
                }
            } header: {
                HStack {
                    Text("Programs Deckhand can use")
                    Spacer()
                    if model.isChecking { ProgressView().controlSize(.small) }
                    Button("Check Again") { Task { await model.refresh() } }.controlSize(.small).disabled(model.isChecking)
                }
            } footer: {
                footer
            }
        }
        .formStyle(.grouped)
        .task { await model.refresh() }
        // the install runs in a terminal: coming back to Deckhand is when it is done
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.hasHomebrew {
                HStack(spacing: 4) {
                    Text("Homebrew is not installed, and it is how these come.")
                    Link("brew.sh", destination: URL(string: "https://brew.sh")!)
                }
            }
            if let failure = model.failure { Text(failure).foregroundStyle(.red) }
            Text("Deckhand works without any of them, and tells you when something needs one. It looks at the programs on this Mac and asks nothing of the network.")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func row(for status: ToolStatus, loaded: Bool) -> some View {
        let tool = status.tool
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol(for: status.state)).foregroundStyle(color(for: status.state))
                Text(tool.displayName).font(.system(size: 13, weight: .semibold))
                Text(loaded ? status.summary : "Checking…").foregroundStyle(.secondary)
                Spacer()
                Link(destination: tool.homepage) { Image(systemName: "arrow.up.right.square") }
                    .help("Open the \(tool.displayName) project")
            }
            Text(tool.benefit).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let path = status.path {
                Text(path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if loaded, let command = status.command {
                    Button(status.state == .missing ? "Install in Terminal" : "Update in Terminal") {
                        Task { await model.runInTerminal(status, in: terminal) }
                    }
                    .disabled(!model.hasHomebrew)
                    Text(command).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
                Spacer()
                if customPaths[tool] != nil {
                    Button("Use the Default") { point(tool, at: nil) }
                }
                Button("Locate…") { FilePicker.chooseFile(extensions: []) { point(tool, at: $0) } }
                    .help("Where \(tool.displayName) is, when it is not in Homebrew's folders")
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private var terminal: TerminalApp { TerminalApp(id: terminalId, customName: terminalCustomName) }

    private func point(_ tool: OptionalTool, at path: String?) {
        tool.customPath = path
        customPaths[tool] = tool.customPath
        Task { await model.refresh() }
    }

    private func symbol(for state: ToolStatus.State) -> String {
        switch state {
        case .missing: "circle.dashed"
        case .ready: "checkmark.circle.fill"
        case .tooOld: "exclamationmark.triangle.fill"
        }
    }

    private func color(for state: ToolStatus.State) -> Color {
        switch state {
        case .missing: .secondary
        case .ready: .green
        case .tooOld: .orange
        }
    }
}
