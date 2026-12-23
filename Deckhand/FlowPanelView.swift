import AppKit
import DeckhandCore
import SwiftUI
import UniformTypeIdentifiers

/// What is done on the selected device, written down as steps: the mirror's taps, swipes and typing, and what an AI does through
/// the tools. The steps can be edited, played again on the device, and exported as a Maestro test.
struct FlowPanelView: View {
    let device: Device
    let model: FlowRecordingViewModel
    let kind: Binding<PanelKind>
    let isFull: Bool
    let onToggleFull: () -> Void
    let onClose: () -> Void

    @State private var selection: Int?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controls
            Divider()
            if model.steps.isEmpty {
                empty
            } else {
                list
            }
            if let message = model.message {
                Divider()
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(model.isError ? Color.red : Color.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
        }
        .background(.background)
    }

    private var header: some View {
        HStack(spacing: 8) {
            PanelKindPicker(kind: kind)
            Spacer()
            PanelHeaderButton(symbol: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                              help: isFull ? "Show the tools again" : "Use the whole right panel", action: onToggleFull)
            PanelHeaderButton(symbol: "xmark", help: "Close", action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var controls: some View {
        @Bindable var model = model
        let isHere = model.device?.id == device.id
        return HStack(spacing: 8) {
            if model.isRecording {
                Button { model.stop() } label: { Label("Stop", systemImage: "stop.circle.fill").foregroundStyle(.red) }
                    .help("Stop writing down what is done")
            } else {
                Button { model.start(on: device) } label: { Label("Record", systemImage: "record.circle") }
                    .disabled(device.state != .running || model.isPlaying)
                    .help(model.steps.isEmpty ? "Start writing down what is done on \(device.name)"
                                              : "Start again, with nothing in the list")
            }
            Button {
                selection.map { model.play(on: device, from: $0) } ?? model.play(on: device)
            } label: { Label("Play", systemImage: "play.fill") }
                .disabled(model.steps.isEmpty || model.isRecording || model.isPlaying || device.state != .running)
                .help(selection == nil ? "Do the steps again on \(device.name)" : "Do the steps again from the selected one")
            if model.isPlaying {
                Button { model.stopPlaying() } label: { Image(systemName: "stop.fill") }.help("Stop playing")
            }
            TextField("Name", text: $model.name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(minWidth: 80, maxWidth: 220)
            Spacer()
            if model.isRecording {
                Text(isHere ? "Recording \(device.name)" : "Recording \(model.device?.name ?? "another device")")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            } else if !model.steps.isEmpty {
                Text("\(model.steps.count) steps").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            exportMenu
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var exportMenu: some View {
        Menu {
            Button("Copy Maestro Flow") { copy(model.maestro) }
            Button("Save Maestro Flow…") { save(model.maestro, name: model.name, type: "yaml") }
            Divider()
            Button("Save Deckhand Flow…") { save(model.flowJSON, name: model.name, type: "json") }
            Button("Open Deckhand Flow…") { open() }
            Divider()
            Button("Clear", role: .destructive) { model.clear() }
                .disabled(model.steps.isEmpty || model.isRecording)
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Take the flow out as a Maestro test, or keep it to play again")
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Spacer()
            Text("No steps yet").font(.headline)
            Text("Press Record, then use the device in the mirror, or let an AI assistant drive it. Each tap, swipe, text and key becomes a step; a tap on a button is kept by the button's text or id, so the test still finds it on another screen.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(Array(model.steps.enumerated()), id: \.offset) { index, step in
                row(index, step)
                    .tag(index)
                    .contextMenu { menu(index, step) }
            }
            .onMove { source, destination in
                guard let from = source.first else { return }
                model.move(from: from, to: destination)
            }
        }
        .listStyle(.plain)
        .onDeleteCommand {
            guard let selection, !model.isRecording else { return }
            model.remove(at: selection)
            self.selection = nil
        }
    }

    private func row(_ index: Int, _ step: FlowStep) -> some View {
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 24, alignment: .trailing)
            Image(systemName: symbol(of: step))
                .frame(width: 16)
                .foregroundStyle(model.playing == index ? Color.accentColor : .secondary)
            Text(step.summary)
                .font(.system(size: 12, weight: model.playing == index ? .semibold : .regular))
                .lineLimit(1)
            if case .tap(let target) = step, !target.hasElement { hint("point") }
            if case .longPress(let target) = step, !target.hasElement { hint("point") }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
    }

    /// A step that is a point, not an element, says so: it breaks on another screen size.
    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9))
            .padding(.horizontal, 4)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
            .help("Nothing there says what it is, so the test taps this point of the screen. An app that draws its own text (a canvas) has no text or id for any test tool to find; an accessibility label gives it one. The screen may also not have been read in time: a tap right after another has no read of the screen it was on.")
    }

    @ViewBuilder
    private func menu(_ index: Int, _ step: FlowStep) -> some View {
        Button("Play from Here") { model.play(on: device, from: index) }
            .disabled(model.isRecording || model.isPlaying || device.state != .running)
        Divider()
        if case .wait(let ms) = step {
            Button("Wait Longer") { model.update(.wait(ms: min(ms + 500, 10_000)), at: index) }
            Button("Wait Less") { model.update(.wait(ms: max(ms - 500, 500)), at: index) }
        } else {
            Button("Insert a Wait Before") { model.insert(.wait(ms: 1000), at: index) }
        }
        if case .type(let text) = step {
            Button("Edit Text…") { editText(text, at: index) }
        }
        if case .tap(let target) = step, target.text != nil, target.id != nil {
            Button("Use the Text, not the Id") { model.update(.tap(FlowTarget(x: target.x, y: target.y, text: target.text)), at: index) }
            Button("Use the Id, not the Text") { model.update(.tap(FlowTarget(x: target.x, y: target.y, id: target.id)), at: index) }
        }
        if case .tap(let target) = step, target.hasElement {
            Button("Use the Point, not the Element") { model.update(.tap(FlowTarget(x: target.x, y: target.y)), at: index) }
        }
        Divider()
        Button("Delete", role: .destructive) { model.remove(at: index) }
            .disabled(model.isRecording)
    }

    private func symbol(of step: FlowStep) -> String {
        switch step {
        case .launch: "app.badge"
        case .tap: "hand.tap"
        case .longPress: "hand.tap.fill"
        case .swipe: "hand.draw"
        case .type: "keyboard"
        case .key: "button.programmable"
        case .wait: "clock"
        case .call: "bolt"
        case .assertCall: "checkmark.seal"
        }
    }

    // MARK: Files

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        model.show("Copied.", error: false)
    }

    private func save(_ text: String, name: String, type: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (name.isEmpty ? "flow" : name) + "." + type
        panel.allowedContentTypes = UTType(filenameExtension: type).map { [$0] } ?? []
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            model.show("Saved \(url.lastPathComponent).", error: false)
        } catch {
            model.show("Could not save: \(error.localizedDescription)", error: true)
        }
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            model.load(try Flow.from(json: Data(contentsOf: url)))
            model.show("Opened \(url.lastPathComponent).", error: false)
        } catch {
            model.show("That is not a flow of Deckhand: \(error.localizedDescription)", error: true)
        }
    }

    private func editText(_ text: String, at index: Int) {
        let alert = NSAlert()
        alert.messageText = "Text to type"
        let field = NSTextField(string: text)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Change")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
        model.update(.type(field.stringValue), at: index)
    }
}
