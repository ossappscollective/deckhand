import AppKit
import DeckhandCore
import SwiftUI

/// What reads the views of a device: one for the whole app.
enum ViewsReader {
    static let screen = DeviceScreen(locateSDK: { Preferences.locateSDK() })
    static func read(_ device: Device) async throws -> ViewTree { try await screen.viewTree(device) }
}

/// The views of the app in front of a device, as a tree: pick one in the list or on the picture to see where it is and what
/// it is.
struct ViewsPanelView: View {
    let device: Device
    let model: ViewInspectorViewModel
    let inspector: InspectorService
    let kind: Binding<PanelKind>
    let isFull: Bool
    let onToggleFull: () -> Void
    let onClose: () -> Void

    private enum Mode { case tree, audit }

    @State private var mode = Mode.tree
    @State private var search = ""
    @State private var relaunching = false
    @State private var relaunchError: String?
    /// Views whose children are folded away. Everything starts open.
    @State private var collapsed: Set<String> = []

    private struct Row: Identifiable {
        let node: ViewNode
        let depth: Int
        var id: String { node.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            searchBar
            Divider()
            inspectorNotice
            content
        }
        .background(.background)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            PanelKindPicker(kind: kind)
            status
            Spacer()
            toggle("scope", "Pick a view on the picture: a click selects the most specific view under it instead of touching the device; click again to select the next one up", isOn: model.isPicking) {
                model.isPicking.toggle()
            }
            toggle("dot.radiowaves.left.and.right", model.isLive ? "Following the screen; click to stop" : "Not following; click to follow the screen",
                   isOn: model.isLive) { model.isLive.toggle() }
            if model.hasChanges {
                PanelHeaderButton(symbol: "arrow.uturn.backward", help: "Put back everything that was changed", tint: .orange) {
                    Task { await model.reset(all: true) }
                }
            }
            PanelHeaderButton(symbol: "arrow.clockwise", help: "Read the views again") { Task { await model.refresh() } }
            Divider().frame(height: 14)
            PanelHeaderButton(symbol: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                              help: isFull ? "Show the tools again" : "Use the whole right panel", action: onToggleFull)
            PanelHeaderButton(symbol: "xmark", help: "Close the views", action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func toggle(_ symbol: String, _ help: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        PanelHeaderButton(symbol: symbol, help: help, tint: isOn ? .accentColor : .secondary, action: action)
    }

    @ViewBuilder
    private var status: some View {
        if let error = model.error {
            Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1).help(error)
        } else if let tree = model.tree {
            Text("\(tree.count) \(tree.source == .viewHierarchy ? "views" : "elements")" + (tree.app.map { " · \($0)" } ?? ""))
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        } else if device.state != .running {
            Text("Start the device to see its views").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 4) {
            Picker("", selection: $mode) {
                Text("Tree").tag(Mode.tree)
                Text(model.issues.isEmpty ? "Audit" : "Audit (\(model.issues.count))").tag(Mode.audit)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            .help("Check the screen for controls a screen reader cannot name, and touch targets that are too small")
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).padding(.leading, 6)
            TextField("Class, id or text", text: $search)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .disabled(mode == .audit)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    /// What a device shows without the inspector inside its app, and how to get it: an iOS app loads it when it starts, and a
    /// debuggable Android app is given it while it runs.
    @ViewBuilder
    private var inspectorNotice: some View {
        if let tree = model.tree, tree.roots.first?.ref == nil, device.state == .running, !(device.platform == .ios && device.isPhysical) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                if !inspector.isAvailable(for: device) {
                    Text("This build of Deckhand has no view inspector for \(device.platform == .ios ? "simulators" : "Android") "
                         + "(\(device.platform == .ios ? "DeckhandInspector" : "DeckhandInspectorAndroid")/build.sh makes it).")
                } else if let message = relaunchError ?? inspector.error {
                    Text(message).foregroundStyle(.red).textSelection(.enabled)
                } else if device.platform == .ios {
                    Text("Accessibility elements only: no classes, few levels. Start the app again with the inspector for every view, and to change them.")
                } else {
                    Text("The device's own dump: no text, and nothing can be changed. A debuggable app can be given the inspector for its text, its properties and to change them.")
                }
                Spacer(minLength: 4)
                if inspector.isAvailable(for: device), inspector.isArmed(device), tree.app != nil || tree.processId != nil {
                    Button(buttonTitle(for: tree)) { startInspector(tree) }
                        .controlSize(.small)
                        .disabled(relaunching)
                }
            }
            .font(.system(size: 11))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.blue.opacity(0.10))
            Divider()
        }
    }

    private func buttonTitle(for tree: ViewTree) -> String {
        if relaunching { return device.platform == .ios ? "Starting…" : "Attaching…" }
        return device.platform == .ios ? "Relaunch \(tree.app ?? "App")" : "Attach to \(tree.app ?? "App")"
    }

    private func startInspector(_ tree: ViewTree) {
        relaunching = true
        relaunchError = nil
        Task {
            do {
                if device.platform == .ios {
                    try await inspector.relaunchForeground(of: tree, on: device)
                } else if let package = tree.app {
                    try await inspector.attachAndroid(device, package: package)
                }
            } catch {
                relaunchError = ErrorMessage.friendly(error)
            }
            relaunching = false
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let tree = model.tree {
            HStack(spacing: 0) {
                if mode == .audit { auditList(of: tree) } else { list(of: tree) }
                Divider()
                ViewDetail(tree: tree, node: model.selected, model: model)
                    .frame(width: 280)
            }
        } else if model.isLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(model.error ?? "No views yet").font(.system(size: 12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// What is wrong with the screen: pick one to select the view on the mirror.
    private func auditList(of tree: ViewTree) -> some View {
        let issues = model.issues.sorted { $0.severity != $1.severity ? $0.severity > $1.severity : false }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if issues.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Nothing to report", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        Text(tree.roots.first?.ref == nil && tree.source == .viewHierarchy
                             ? "Sizes are checked from the device's dump. Attach the inspector to check labels too."
                             : "Every control that can be touched has a label and is big enough.")
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11.5))
                    .padding(10)
                }
                ForEach(issues) { issue in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: issue.severity == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(issue.severity == .error ? Color.red : Color.orange)
                            .font(.system(size: 11))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(issue.rule.title).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                            Text(issue.message).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(issue.nodeId == model.selectedId ? Color.accentColor.opacity(0.25) : .clear)
                    .contentShape(Rectangle())
                    .onTapGesture { model.selectedId = issue.nodeId }
                    .onHover { inside in
                        if inside { model.hoveredId = issue.nodeId } else if model.hoveredId == issue.nodeId { model.hoveredId = nil }
                    }
                    Divider()
                }
            }
        }
    }

    private func rows(of tree: ViewTree) -> [Row] {
        let query = search.trimmingCharacters(in: .whitespaces)
        func matches(_ node: ViewNode) -> Bool {
            [node.className, node.identifier, node.label, node.value].contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
        // while searching, a view shows when it or a view inside it matches, and nothing is folded
        func wanted(_ node: ViewNode) -> Bool { query.isEmpty || matches(node) || node.children.contains(where: wanted) }
        var result: [Row] = []
        func walk(_ node: ViewNode, depth: Int) {
            guard wanted(node) else { return }
            result.append(Row(node: node, depth: depth))
            guard query.isEmpty ? !collapsed.contains(node.id) : true else { return }
            for child in node.children { walk(child, depth: depth + 1) }
        }
        for root in tree.roots { walk(root, depth: 0) }
        return result
    }

    private func list(of tree: ViewTree) -> some View {
        let rows = rows(of: tree)
        // the views around the selected one: a deep tree is read by its parents
        let ancestors = Set(model.selectedId.map { tree.path(to: $0).dropLast().map(\.id) } ?? [])
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                // a deep tree is wider than the list: it scrolls sideways, and keeps every level of its indentation
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            ViewRow(node: row.node, depth: row.depth, isSelected: row.id == model.selectedId,
                                    isAncestor: ancestors.contains(row.id),
                                    isHovered: row.id == model.hoveredId, isFolded: collapsed.contains(row.id),
                                    canFold: search.isEmpty && !row.node.children.isEmpty,
                                    onFold: { if !collapsed.insert(row.id).inserted { collapsed.remove(row.id) } },
                                    onSelect: { model.selectedId = row.id },
                                    onHover: { inside in
                                        if inside { model.hoveredId = row.id } else if model.hoveredId == row.id { model.hoveredId = nil }
                                    })
                                .frame(minWidth: viewport.size.width, alignment: .leading)
                                .id(row.id)
                        }
                    }
                }
                .onChange(of: model.selectedId) { _, id in
                    guard let id else { return }
                    // a view picked on the picture may be inside a folded one
                    let folded = tree.path(to: id).dropLast().map(\.id).filter(collapsed.contains)
                    if !folded.isEmpty { collapsed.subtract(folded) }
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }
}

private struct ViewRow: View {
    let node: ViewNode
    let depth: Int
    let isSelected: Bool
    /// A view that holds the selected one.
    let isAncestor: Bool
    let isHovered: Bool
    let isFolded: Bool
    let canFold: Bool
    let onFold: () -> Void
    let onSelect: () -> Void
    let onHover: (Bool) -> Void

    private static let indentStep: CGFloat = 10

    var body: some View {
        HStack(spacing: 0) {
            // a line for each level the row is inside, joining the rows of a parent from its first child to its last
            ForEach(0..<depth, id: \.self) { _ in
                Color.clear
                    .frame(width: Self.indentStep)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.13)).frame(width: 1) }
            }
            HStack(spacing: 4) {
                Button(action: onFold) {
                    Image(systemName: isFolded ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canFold ? 1 : 0)
                .disabled(!canFold)
                Text(node.shortName)
                    .lineLimit(1)
                    .fixedSize()
                    .font(.system(size: 11.5, weight: isAncestor ? .bold : .medium, design: .monospaced))
                    .foregroundStyle(node.isShown ? Color.primary : Color.secondary)
                    .strikethrough(node.visibility == .gone, color: .secondary)
                if let label = node.label {
                    Text("“\(label)”").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                if let identifier = node.identifier {
                    Text(identifier.split(separator: "/").last.map(String.init) ?? identifier)
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                }
                Spacer(minLength: 0)
                if node.visibility != .visible {
                    Image(systemName: node.visibility == .gone ? "eye.slash" : "eye.slash.fill")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                        .help(node.visibility == .gone ? "Gone: takes no room" : "Invisible: takes room, draws nothing")
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 2)
        }
        .padding(.leading, 6)
        .background(background)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover(perform: onHover)
    }

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.25) }
        if isHovered { return Color.primary.opacity(0.07) }
        // the parents of the selected view stand out, so a deep row can be followed up to where it belongs
        return isAncestor ? Color.accentColor.opacity(0.09) : .clear
    }
}

/// What is known about the selected view.
private struct ViewDetail: View {
    let tree: ViewTree
    let node: ViewNode?
    let model: ViewInspectorViewModel

    var body: some View {
        ScrollView {
            if let node {
                VStack(alignment: .leading, spacing: 6) {
                    Text(node.shortName).font(.system(size: 13, weight: .semibold, design: .monospaced))
                    field("Class", node.readableClass)
                    field("Id", node.identifier)
                    field("Text", node.label)
                    field("Value", node.value)
                    field("Frame", "\(node.x), \(node.y)  ·  \(node.width) × \(node.height) px")
                    field("State", state(of: node))
                    field("Path", tree.path(to: node.id).map(\.shortName).joined(separator: " › "))
                    Menu("Copy") {
                        Button("Class") { copy(node.readableClass) }
                        if let identifier = node.identifier { Button("Id") { copy(identifier) } }
                        Button("Frame") { copy("\(node.x), \(node.y), \(node.width), \(node.height)") }
                        Button("Path") { copy(tree.path(to: node.id).map(\.shortName).joined(separator: " › ")) }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .controlSize(.small)
                    if model.canEdit {
                        Divider()
                        ViewPropertyEditor(model: model)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Select a view in the list, or turn on picking and click the picture.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
            }
        }
    }

    @ViewBuilder
    private func field(_ title: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.tertiary).textCase(.uppercase)
                Text(value).font(.system(size: 11)).textSelection(.enabled)
            }
        }
    }

    private func state(of node: ViewNode) -> String {
        var parts: [String] = []
        switch node.visibility {
        case .visible: parts.append(node.isShown ? "shown" : "inside a view that is not shown")
        case .invisible: parts.append("invisible")
        case .gone: parts.append("gone")
        }
        if !node.enabled { parts.append("disabled") }
        parts += node.traits
        return parts.joined(separator: ", ")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Draws the picked and the hovered view over the picture of their device, and while picking takes the clicks.
struct ViewHighlightOverlay: View {
    let device: Device
    let controller: MirrorController
    @Environment(ViewInspectorViewModel.self) private var views

    var body: some View {
        if views.device?.id == device.id, let tree = views.tree, let picture = controller.displaySize,
           picture.width > 0, picture.height > 0, tree.size.width > 0, tree.size.height > 0 {
            GeometryReader { geometry in
                let fit = Self.fit(picture, in: geometry.size)
                let scale = CGSize(width: fit.width / CGFloat(tree.size.width), height: fit.height / CGFloat(tree.size.height))
                ZStack(alignment: .topLeading) {
                    if let hovered = views.hovered, hovered.id != views.selectedId {
                        box(hovered, fit: fit, scale: scale, strong: false)
                    }
                    if let selected = views.selected { box(selected, fit: fit, scale: scale, strong: true) }
                    if views.isPicking { picker(fit: fit, scale: scale) }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            }
            .allowsHitTesting(views.isPicking)
        }
    }

    private func box(_ node: ViewNode, fit: CGRect, scale: CGSize, strong: Bool) -> some View {
        Rectangle()
            .fill(Color.accentColor.opacity(strong ? 0.22 : 0.12))
            .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(strong ? 1 : 0.6), lineWidth: strong ? 2 : 1))
            .frame(width: max(CGFloat(node.width) * scale.width, 2), height: max(CGFloat(node.height) * scale.height, 2))
            .offset(x: fit.minX + CGFloat(node.x) * scale.width, y: fit.minY + CGFloat(node.y) * scale.height)
            .allowsHitTesting(false)
    }

    private func picker(fit: CGRect, scale: CGSize) -> some View {
        func pixel(_ point: CGPoint) -> (x: Int, y: Int) {
            (Int(((point.x - fit.minX) / scale.width).rounded(.down)), Int(((point.y - fit.minY) / scale.height).rounded(.down)))
        }
        return Color.clear
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): let p = pixel(point); views.hover(atX: p.x, y: p.y)
                case .ended: views.hoveredId = nil
                }
            }
            .gesture(SpatialTapGesture().onEnded { value in
                let p = pixel(value.location)
                views.select(atX: p.x, y: p.y)
            })
    }

    /// The picture, shrunk to fit and centred, as the mirror lays it out.
    static func fit(_ picture: CGSize, in area: CGSize) -> CGRect {
        let scale = min(area.width / picture.width, area.height / picture.height)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return CGRect(x: (area.width - size.width) / 2, y: (area.height - size.height) / 2, width: size.width, height: size.height)
    }
}
