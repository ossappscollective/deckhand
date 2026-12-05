import DeckhandCore
import SwiftUI

/// What AI assistants asked Deckhand to do, as it happens, and the person's hand on it: pause, read-only, no destructive tools.
struct AIPanelView: View {
    let controller: MCPController
    let kind: Binding<PanelKind>
    let isFull: Bool
    let onToggleFull: () -> Void
    let onClose: () -> Void

    var body: some View {
        @Bindable var controller = controller
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PanelKindPicker(kind: kind)
                status
                Spacer()
                Button {
                    controller.isPaused.toggle()
                } label: {
                    Label(controller.isPaused ? "Resume AI" : "Pause AI", systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .medium))
                }
                .controlSize(.small)
                .tint(controller.isPaused ? .orange : nil)
                .help(controller.isPaused ? "Let AI assistants act again" : "Refuse everything an AI asks, until resumed")
                Menu {
                    Toggle("Read-only", isOn: $controller.isReadOnly)
                    Toggle("Allow destructive tools", isOn: $controller.allowsDestructive)
                } label: {
                    Image(systemName: "lock.shield").foregroundStyle(controller.isReadOnly || !controller.allowsDestructive ? Color.orange : .secondary)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("What the AI may do")
                PanelHeaderButton(symbol: "trash", help: "Clear the list") { controller.log.clear() }
                Divider().frame(height: 14)
                PanelHeaderButton(symbol: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                  help: isFull ? "Show the tools again" : "Use the whole right panel", action: onToggleFull)
                PanelHeaderButton(symbol: "xmark", help: "Close", action: onClose)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            if controller.isPaused || controller.isReadOnly || !controller.allowsDestructive { limits }
            list
        }
        .background(.background)
    }

    @ViewBuilder
    private var status: some View {
        switch controller.state {
        case .off: Text("The MCP server is off: Settings › MCP").font(.system(size: 11)).foregroundStyle(.secondary)
        case .running(let port): Text("Listening on 127.0.0.1:\(port)").font(.system(size: 11)).foregroundStyle(.secondary)
        case .failed(let message): Text(message).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
        }
    }

    private var limits: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(controller.isPaused ? "Paused: every call is refused."
                 : controller.isReadOnly ? "Read-only: calls that change anything are refused."
                 : "Destructive tools are off: erase, uninstall, clear data and the shell are refused.")
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.orange.opacity(0.12))
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if controller.log.calls.isEmpty {
                        Text(controller.state == .off ? "Turn the MCP server on in Settings, then connect an assistant."
                             : "Nothing yet. What an assistant asks Deckhand to do shows here.")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).padding(10)
                    }
                    ForEach(controller.log.calls) { call in
                        CallRow(call: call).id(call.id)
                        Divider()
                    }
                }
            }
            .onChange(of: controller.log.calls.last?.id) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(id, anchor: .bottom) } }
            }
        }
    }
}

private struct CallRow: View {
    let call: MCPCall

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            icon.frame(width: 14)
            Text(call.time.formatted(date: .omitted, time: .standard))
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(call.tool).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    if let duration = call.duration, call.outcome != .running {
                        Text(duration < 1 ? "\(Int(duration * 1000)) ms" : String(format: "%.1f s", duration))
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                }
                if !call.summary.isEmpty { Text(call.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2) }
                switch call.outcome {
                case .failed(let message), .refused(let message):
                    Text(message).font(.system(size: 11)).foregroundStyle(call.outcome == .running ? .secondary : Color.red.opacity(0.9))
                        .lineLimit(3).textSelection(.enabled)
                default: EmptyView()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private var icon: some View {
        switch call.outcome {
        case .running: ProgressView().controlSize(.mini)
        case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 11))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.system(size: 11))
        case .refused: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.system(size: 11))
        }
    }
}
