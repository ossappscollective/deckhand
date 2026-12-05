import AppKit
import DeckhandCore
import SwiftUI

/// The properties of the selected view, with a control for each that can be changed. A change goes to the app at once, and
/// the picture shows it.
struct ViewPropertyEditor: View {
    let model: ViewInspectorViewModel

    private var groups: [(name: String, items: [ViewProperty])] {
        var order: [String] = []
        // the class is already at the top of the detail
        let shown = model.properties.filter { $0.key != "class" }
        for property in shown where !order.contains(property.group) { order.append(property.group) }
        return order.map { name in (name, shown.filter { $0.group == name }) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.propertiesError {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                if let hidden = model.properties.first(where: { $0.key == "hidden" }) {
                    Button(hidden.value.bool == true ? "Show" : "Hide") {
                        Task { await model.setProperty("hidden", to: .bool(hidden.value.bool != true)) }
                    }
                } else if let visibility = model.properties.first(where: { $0.key == "visibility" }) {
                    // Android: a view is visible, invisible (it keeps its room) or gone
                    Button(visibility.value.string == "visible" ? "Hide" : "Show") {
                        Task { await model.setProperty("visibility", to: .string(visibility.value.string == "visible" ? "invisible" : "visible")) }
                    }
                }
                Button("Reset View") { Task { await model.reset(all: false) } }
                    .disabled(!model.properties.contains(where: \.edited))
            }
            .controlSize(.small)
            ForEach(groups, id: \.name) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.name).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    ForEach(group.items) { property in
                        PropertyRow(property: property) { value in Task { await model.setProperty(property.key, to: value) } }
                    }
                }
            }
        }
    }
}

private struct PropertyRow: View {
    let property: ViewProperty
    let commit: (JSONValue) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(property.title).font(.system(size: 11)).foregroundStyle(property.readOnly ? .secondary : .primary)
                if property.edited { Circle().fill(.orange).frame(width: 5, height: 5).help("Changed") }
            }
            control
        }
    }

    @ViewBuilder
    private var control: some View {
        switch property.kind {
        case .info:
            Text(property.value.string ?? "").font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
        case .bool:
            Toggle("", isOn: Binding(get: { property.value.bool ?? false }, set: { commit(.bool($0)) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        case .number:
            NumberControl(property: property, commit: commit)
        case .string:
            TextControl(text: property.value.string ?? "", commit: { commit(.string($0)) })
        case .color:
            ColorControl(hex: property.value.string, commit: commit)
        case .rect:
            RectControl(values: (property.value.array ?? []).map { $0.double ?? 0 }, commit: commit)
        case .choice:
            Picker("", selection: Binding(get: { property.value.string ?? "" }, set: { commit(.string($0)) })) {
                ForEach(property.options, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().controlSize(.small).fixedSize()
        }
    }
}

private struct NumberControl: View {
    let property: ViewProperty
    let commit: (JSONValue) -> Void
    @State private var draft: Double?

    var body: some View {
        let low = property.minimum ?? 0, high = property.maximum ?? 100
        HStack(spacing: 6) {
            Slider(value: Binding(get: { draft ?? property.value.double ?? 0 }, set: { draft = $0 }), in: low...high,
                   step: property.step ?? 1) { editing in
                if !editing, let value = draft {
                    commit(.double(value))
                    draft = nil
                }
            }
            .controlSize(.small)
            Text((draft ?? property.value.double ?? 0).formatted(.number.precision(.fractionLength(0...2))))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .disabled(property.readOnly)
    }
}

private struct TextControl: View {
    let text: String
    let commit: (String) -> Void
    @State private var draft: String?

    var body: some View {
        TextField("", text: Binding(get: { draft ?? text }, set: { draft = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11))
            .controlSize(.small)
            .onSubmit {
                if let value = draft { commit(value) }
                draft = nil
            }
    }
}

private struct ColorControl: View {
    let hex: String?
    let commit: (JSONValue) -> Void
    @State private var pending: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 6) {
            ColorPicker("", selection: Binding(
                get: { Color(hex: hex) ?? .clear },
                set: { color in
                    // dragging in the picker changes the colour many times a second
                    pending?.cancel()
                    pending = Task {
                        try? await Task.sleep(for: .milliseconds(150))
                        if !Task.isCancelled { commit(.string(color.hexString)) }
                    }
                }), supportsOpacity: true)
                .labelsHidden()
            Text(hex ?? "none").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            if hex != nil {
                Button { commit(.null) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain).help("No colour")
            }
        }
    }
}

private struct RectControl: View {
    let values: [Double]
    let commit: (JSONValue) -> Void
    @State private var draft: [String]?

    var body: some View {
        let names = ["x", "y", "w", "h"]
        HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { index in
                VStack(spacing: 0) {
                    TextField("", text: Binding(
                        get: { draft?[index] ?? format(values.indices.contains(index) ? values[index] : 0) },
                        set: { value in
                            var next = draft ?? (0..<4).map { format(values.indices.contains($0) ? values[$0] : 0) }
                            next[index] = value
                            draft = next
                        }))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10, design: .monospaced))
                        .controlSize(.mini)
                        .onSubmit {
                            guard let draft else { return }
                            commit(.array(draft.map { .double(Double($0) ?? 0) }))
                            self.draft = nil
                        }
                    Text(names[index]).font(.system(size: 9)).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func format(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1)).grouping(.never)) }
}

private extension Color {
    /// `#RRGGBB` or `#RRGGBBAA`.
    init?(hex: String?) {
        guard let hex else { return nil }
        let digits = hex.replacingOccurrences(of: "#", with: "")
        guard digits.count == 6 || digits.count == 8, let number = UInt64(digits, radix: 16) else { return nil }
        let hasAlpha = digits.count == 8
        let red = Double((number >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let green = Double((number >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let blue = Double((number >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let alpha = hasAlpha ? Double(number & 0xFF) / 255 : 1
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var hexString: String {
        let color = NSColor(self).usingColorSpace(.sRGB) ?? .black
        func byte(_ value: CGFloat) -> Int { Int((value * 255).rounded()) }
        return String(format: "#%02X%02X%02X%02X", byte(color.redComponent), byte(color.greenComponent), byte(color.blueComponent),
                      byte(color.alphaComponent))
    }
}
