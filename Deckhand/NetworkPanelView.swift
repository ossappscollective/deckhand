import AppKit
import DeckhandCore
import SwiftUI

/// HTTP and HTTPS traffic of the selected device: a request list with search and filters, and a detail pane.
struct NetworkPanelView: View {
    let device: Device
    /// The devices on the stage: with several, their requests are in the list together and each can be shown or hidden.
    let stage: [PanelDevice]
    let model: NetworkViewModel
    let kind: Binding<PanelKind>
    let isFull: Bool
    /// Gives a device of the stage the focus.
    let onFocus: (String) -> Void
    let onToggleFull: () -> Void
    let onClose: () -> Void

    @AppStorage("networkColumnLayout") private var layoutJSON = ""
    @AppStorage("networkRoutesMac") private var routesMac = true
    @State private var showSetup = false
    @State private var dismissedTrust: Set<String> = []
    @State private var showCustomConditions = false
    @State private var showRules = false
    @State private var ruleDraft: NetworkRule?
    @State private var repeatDraft: HTTPFlow?
    @State private var isAtBottom = true
    @State private var scrollRequest = 0

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            header
            Divider()
            if showsDevices {
                deviceChips(selection: $model.shownDevices)
                Divider()
            }
            filterBar(filter: $model.filter)
            Divider()
            banner
            PanelColumnHeader(layout: Binding(get: { layout }, set: { layout = $0 }), showsTimeFormat: true, leftOut: leftOut)
            Divider()
            if model.selectedFlow != nil {
                VSplitView {
                    list.frame(minHeight: 90)
                    FlowDetailView(flow: model.selectedFlow!, model: model, close: { model.selectedFlowId = nil })
                        .frame(minHeight: 140)
                }
            } else {
                list
            }
        }
        .background(.background)
        .environment(\.ruleActions, ruleActions)
        .sheet(item: $ruleDraft) { rule in
            RuleEditor(initial: rule) { saved in
                if model.rules.contains(where: { $0.id == saved.id }) { model.updateRule(saved) } else { model.addRule(saved) }
            }
        }
        .sheet(item: $repeatDraft) { flow in
            RepeatEditor(flow: flow) { method, url, headers, body in
                Task { model.selectedFlowId = await model.repeatRequest(flow, method: method, url: url, headers: headers, body: body).id }
            }
        }
        .onAppear { isAtBottom = true }
        .task(id: StageKey(devices: stage.map(\.device), focus: device.id)) {
            await model.setStage(stage.map(\.device), focus: device)
        }
    }

    /// What the model follows: the devices on the stage, and which has the focus.
    private struct StageKey: Equatable {
        let devices: [Device]
        let focus: String
    }

    private var showsDevices: Bool { stage.count > 1 }

    /// The device column is there to tell devices apart, so a stage of one has none.
    private var leftOut: Set<HTTPColumn> { showsDevices ? [] : [.device] }

    private var tags: [String: PanelDevice] { Dictionary(uniqueKeysWithValues: stage.map { ($0.id, $0) }) }

    // MARK: Devices

    /// A chip for each device: its name shows or hides its requests, and its record button starts or stops capturing it,
    /// which changes the device's proxy and so is never done by putting a device on the stage.
    private func deviceChips(selection: Binding<DeviceSelection>) -> some View {
        DeviceChips(devices: stage, selection: selection, focus: device.id, onFocus: onFocus) { entry in
            HStack(spacing: 4) {
                if model.conditions(for: entry.device).isLimited {
                    Text(model.conditions(for: entry.device).name).font(.system(size: 10)).foregroundStyle(.orange)
                }
                Button { Task { await toggleCapture(entry.device) } } label: {
                    Image(systemName: model.isCapturing(entry.device) ? "record.circle.fill" : "record.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(model.isCapturing(entry.device) ? Color.red : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(entry.device.state != .running)
                .help(model.isCapturing(entry.device) ? "Stop capturing \(entry.device.name)" : "Start capturing \(entry.device.name)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private func toggleCapture(_ device: Device) async {
        if model.isCapturing(device) {
            await model.stopCapture(device)
        } else {
            await model.start(routeMac: routesMac && device.platform == .ios && !device.isPhysical, for: device)
        }
    }

    private var layout: HTTPColumnLayout {
        get { HTTPColumnLayout(json: layoutJSON) ?? HTTPColumnLayout() }
        nonmutating set { layoutJSON = newValue.json }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            PanelKindPicker(kind: kind)
            if !showsDevices { captureToggle }
            statusText
            Spacer()
            rulesButton
            conditionsMenu
            if model.hasRadios(device) { RadiosMenu(device: device) }
            Button { showSetup.toggle() } label: {
                Label("Set Up", systemImage: "checklist")
                    .labelStyle(.titleAndIcon).font(.system(size: 11)).fixedSize()
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showSetup, arrowEdge: .bottom) {
                DeviceSetupView(device: device, model: model, routesMac: $routesMac)
            }
            PanelHeaderButton(symbol: model.isPaused ? "play.fill" : "pause.fill", help: model.isPaused ? "Resume" : "Pause") {
                model.isPaused.toggle()
            }
            PanelHeaderButton(symbol: "arrow.down.to.line", help: isAtBottom ? "Following the newest request" : "Jump to the newest request and follow",
                              tint: isAtBottom ? .accentColor : .secondary) { scrollRequest += 1 }
            PanelHeaderButton(symbol: "trash", help: "Clear") { model.clear() }
            Divider().frame(height: 14)
            PanelHeaderButton(symbol: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                              help: isFull ? "Show the tools again" : "Use the whole right panel", action: onToggleFull)
            PanelHeaderButton(symbol: "xmark", help: "Close", action: onClose)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: Rules

    private var rulesButton: some View {
        Button { showRules.toggle() } label: {
            // an icon and a count: the header has no room for a word
            HStack(spacing: 2) {
                Image(systemName: "wand.and.stars")
                if !model.rules.isEmpty { Text("\(model.rules.count)").font(.system(size: 10, weight: .semibold)) }
            }
            .foregroundStyle(model.rules.contains { $0.isEnabled } ? Color.orange : Color.secondary)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(model.rules.isEmpty ? "Rules: answer, block or slow down requests of your own choosing"
                                  : "Rules: \(model.rules.count) (\(model.rules.filter(\.isEnabled).count) on)")
        .popover(isPresented: $showRules, arrowEdge: .bottom) {
            RulesPopover(model: model, onEdit: { ruleDraft = $0 },
                         onNew: { ruleDraft = NetworkRule(pattern: "", action: .respond(MockResponse())) })
        }
    }

    /// The rule a request leads to, for the editor to start from.
    private func draft(for flow: HTTPFlow, action: NetworkRule.Action) -> NetworkRule {
        NetworkRule(method: nil, pattern: rulePattern(for: flow), action: action)
    }

    private var ruleActions: RuleActions {
        RuleActions(
            mock: { flow in
                let response = MockResponse(status: flow.status ?? 200,
                                            headers: flow.responseContentType.map { [HTTPHeader("Content-Type", $0)] } ?? [],
                                            body: flow.isResponseBodyTruncated ? Data() : FlowFormatter.responseBody(of: flow))
                ruleDraft = draft(for: flow, action: .respond(response))
            },
            block: { flow in model.addRule(draft(for: flow, action: .block)) },
            delay: { flow in ruleDraft = draft(for: flow, action: .delay(milliseconds: 3000)) },
            mapToFile: { flow in ruleDraft = draft(for: flow, action: .mapLocal(path: "", status: flow.status ?? 200)) },
            repeatFlow: { flow in Task { model.selectedFlowId = await model.repeatRequest(flow).id } },
            editAndRepeat: { flow in repeatDraft = flow })
    }

    // MARK: Network conditions

    private var conditionsMenu: some View {
        Menu {
            ForEach(NetworkConditions.presets) { preset in
                Button {
                    Task { await model.setConditions(preset, for: device) }
                } label: {
                    let text = preset.isLimited ? "\(preset.name) · \(preset.summary)" : preset.name
                    if model.conditions.name == preset.name { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
            Divider()
            Button("Custom…") { showCustomConditions = true }
            Divider()
            Text(model.slowsEmulator ? "The emulator slows down all of its traffic, capturing or not."
                 : "Choosing a speed starts capturing this device by itself; No Limit stops it again.")
        } label: {
            Label(model.conditions.isLimited ? model.conditions.name : "Network", systemImage: "gauge.with.dots.needle.33percent")
                .labelStyle(.titleAndIcon).font(.system(size: 11))
                .foregroundStyle(model.conditions.isLimited ? Color.orange : Color.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(model.conditions.isLimited ? "Network slowed down: \(model.conditions.name), \(model.conditions.summary)" : "Slow the network down or cut it")
        .popover(isPresented: $showCustomConditions, arrowEdge: .bottom) {
            CustomConditionsView(initial: model.conditions) { conditions in
                showCustomConditions = false
                Task { await model.setConditions(conditions, for: device) }
            }
        }
    }

    private var captureToggle: some View {
        Button {
            Task {
                if model.isCapturing(device) { await model.stopCapture(device) }
                else { await model.start(routeMac: routesMac && device.platform == .ios && !device.isPhysical, for: device) }
            }
        } label: {
            Label(model.isCapturing(device) ? "Stop" : "Capture", systemImage: model.isCapturing(device) ? "stop.circle.fill" : "record.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(model.isCapturing(device) ? Color.red : Color.primary)
        }
        .controlSize(.small)
        .help(model.isCapturing(device) ? "Stop capturing \(device.name). The Mac's proxy settings are put back with the last device."
              : "Start capturing \(device.name)")
    }

    @ViewBuilder
    private var statusText: some View {
        switch model.state {
        case .running(let port) where model.isCapturing(device) || showsDevices && !model.captured.isEmpty:
            Text("port \(String(port))")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
        case .failed(let message):
            Text(message).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
        case .running, .stopped:
            Text("Press Capture to start").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
        }
    }

    // MARK: Filters

    private func filterBar(filter: Binding<HTTPFilter>) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: filter.query).textFieldStyle(.plain).font(.system(size: 12))
                if !filter.wrappedValue.query.isEmpty {
                    Button { filter.wrappedValue.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                Menu {
                    ForEach(HTTPFilter.Scope.allCases, id: \.self) { scope in
                        Toggle(scope.title, isOn: Binding(
                            get: { filter.wrappedValue.scopes.contains(scope) },
                            set: { on in
                                if on { filter.wrappedValue.scopes.insert(scope) } else if filter.wrappedValue.scopes.count > 1 { filter.wrappedValue.scopes.remove(scope) }
                            }))
                    }
                    Divider()
                    Toggle("Regular expression", isOn: filter.isRegex)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("What the search looks at")
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(filter.wrappedValue.isValid ? Color.clear : Color.red))

            Menu {
                ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], id: \.self) { method in
                    Toggle(method, isOn: Binding(
                        get: { filter.wrappedValue.methods.contains(method) },
                        set: { on in if on { filter.wrappedValue.methods.insert(method) } else { filter.wrappedValue.methods.remove(method) } }))
                }
                Divider()
                Button("Any method") { filter.wrappedValue.methods = [] }
            } label: {
                Text(filter.wrappedValue.methods.isEmpty ? "Methods" : filter.wrappedValue.methods.sorted().joined(separator: ","))
            }
            .menuStyle(.borderlessButton).fixedSize()

            Menu {
                ForEach([(2, "2xx Success"), (3, "3xx Redirect"), (4, "4xx Client error"), (5, "5xx Server error"), (0, "Failed")], id: \.0) { item in
                    Toggle(item.1, isOn: Binding(
                        get: { filter.wrappedValue.statusClasses.contains(item.0) },
                        set: { on in if on { filter.wrappedValue.statusClasses.insert(item.0) } else { filter.wrappedValue.statusClasses.remove(item.0) } }))
                }
                Divider()
                Button("Any status") { filter.wrappedValue.statusClasses = [] }
            } label: {
                Text(filter.wrappedValue.statusClasses.isEmpty ? "Status" : filter.wrappedValue.statusClasses.sorted().map { $0 == 0 ? "failed" : "\($0)xx" }.joined(separator: ","))
            }
            .menuStyle(.borderlessButton).fixedSize()

            AppFilterButton(selection: filter.apps, apps: model.apps, yourApps: [], isFindingApp: false, message: nil,
                            onCurrentApp: {}, loadYourApps: {}, seenTitle: "Seen in the traffic", showsCurrentApp: false)

            Menu {
                Toggle(showsDevices ? "Only devices in the view" : "Only this device", isOn: Binding(get: { model.limitsToDevice }, set: { model.limitsToDevice = $0 }))
                Toggle("Hide tunnels", isOn: filter.hidesTunnels)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: Banner

    @ViewBuilder
    private var banner: some View {
        if let message = model.setupMessage {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill").foregroundStyle(.blue)
                Text(message).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Button { model.dismissSetupMessage() } label: {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("Hide")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.blue.opacity(0.10))
            Divider()
        }
        if model.isCapturing(device), !model.deviceState.proxyConfigured {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("\(device.name) is not sending its traffic here yet.")
                    .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                Button("Set Up") { Task { await model.setUp(device) } }.controlSize(.small).disabled(model.isWorking)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.orange.opacity(0.12))
            Divider()
        } else if model.isCapturing(device), device.platform == .android, !dismissedTrust.contains(device.id),
                  let trust = model.deviceState.androidTrust, trust != .system {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(trust == .locked
                     ? "System trust disabled: HTTPS is only decrypted for apps that trust user certificates. This device cannot be rooted (Google Play image or production build); use a Google APIs or AOSP emulator image to decrypt every app."
                     : "System trust is off: apps that ignore user certificates fail. This device allows root, so the certificate can be trusted by every app.")
                    .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
                if trust == .rootable {
                    Button("Trust System-Wide") { Task { await model.installCertificate(on: device) } }
                        .controlSize(.small).disabled(model.isWorking)
                }
                Button { dismissedTrust.insert(device.id) } label: {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("Hide")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.orange.opacity(0.12))
            Divider()
        }
    }

    // MARK: List

    private var waitingText: String {
        if showsDevices { return stage.contains { model.isCapturing($0.device) } ? "Waiting for requests…" : "Capture is off" }
        return model.isCapturing(device) ? "Waiting for requests from \(device.name)…" : "Capture is off"
    }

    @ViewBuilder
    private var list: some View {
        if model.visible.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Text(waitingText)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visible) { flow in
                        FlowRow(flow: flow, layout: layout, leftOut: leftOut, device: model.deviceId(of: flow).flatMap { tags[$0] },
                                isSelected: model.selectedFlowId == flow.id)
                            .contentShape(Rectangle())
                            .onTapGesture { model.selectedFlowId = flow.id }
                            .contextMenu { FlowActions(flow: flow, model: model) }
                    }
                }
            }
            .followsTail(isFollowing: $isAtBottom, jump: scrollRequest)
        }
    }
}

private struct FlowRow: View {
    let flow: HTTPFlow
    let layout: HTTPColumnLayout
    let leftOut: Set<HTTPColumn>
    /// The device that sent the request, when several are on the stage.
    let device: PanelDevice?
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            ForEach(layout.visible(without: leftOut), id: \.self) { column in cell(column) }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.28) : (flow.state == .failed ? Color.red.opacity(0.08) : Color.clear))
        .overlay(alignment: .leading) {
            if let device { Rectangle().fill(device.tint).frame(width: 2) }
        }
    }

    @ViewBuilder
    private func cell(_ column: HTTPColumn) -> some View {
        let width = layout.width(of: column)
        switch column {
        case .id: Text("\(flow.id)").foregroundStyle(.secondary).frame(width: width, alignment: .leading)
        case .device:
            HStack(spacing: 4) {
                if let device { RoundedRectangle(cornerRadius: 2).fill(device.tint).frame(width: 7, height: 7) }
                Text(device?.device.name ?? "").foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        case .time: Text(layout.timeFormat.format(flow.timeText)).foregroundStyle(.secondary).frame(width: width, alignment: .leading)
        case .status: Text(flow.statusText).foregroundStyle(statusColor).frame(width: width, alignment: .leading)
        case .method: Text(flow.method).fontWeight(.semibold).frame(width: width, alignment: .leading)
        case .host: Text(flow.host).lineLimit(1).truncationMode(.middle).frame(width: width, alignment: .leading)
        case .path:
            HStack(spacing: 4) {
                if flow.ruleName != nil {
                    Image(systemName: "wand.and.stars").foregroundStyle(.orange).font(.system(size: 10)).help("Answered by the rule “\(flow.ruleName ?? "")”")
                }
                Text(flow.isTunnel && flow.path.isEmpty ? "" : flow.path).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(flow.isHTTPS ? Color.primary : Color.orange)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .app: Text(flow.appName).foregroundStyle(.secondary).lineLimit(1).frame(width: width, alignment: .leading)
        case .type: Text(flow.kind).foregroundStyle(.secondary).lineLimit(1).frame(width: width, alignment: .leading)
        case .size:
            Text(flow.state == .waiting ? "" : FlowFormatter.sizeText(flow.responseBodySize)).foregroundStyle(.secondary)
                .frame(width: width, alignment: .trailing)
        case .duration:
            Text(FlowFormatter.durationText(flow.duration)).foregroundStyle(.secondary).frame(width: width, alignment: .trailing)
        }
    }

    private var statusColor: Color {
        guard let status = flow.status else { return flow.state == .failed ? .red : .secondary }
        switch status / 100 {
        case 2: return .green
        case 3: return .blue
        case 4: return .orange
        default: return .red
        }
    }
}

/// Copy, save and filter actions for one request, used by the context menu and the detail header.
struct FlowActions: View {
    let flow: HTTPFlow
    let model: NetworkViewModel
    @Environment(\.ruleActions) private var actions

    var body: some View {
        Button("Copy URL") { copy(flow.urlString) }
        Button("Copy as cURL") { copy(FlowFormatter.curl(for: flow)) }
        Menu("Copy") {
            Button("Request Headers") { copy(FlowFormatter.headersText(flow.requestHeaders)) }
            Button("Response Headers") { copy(FlowFormatter.headersText(flow.responseHeaders)) }
            Button("Request Body") { copy(String(decoding: FlowFormatter.requestBody(of: flow), as: UTF8.self)) }
            Button("Response Body") { copy(String(decoding: FlowFormatter.responseBody(of: flow), as: UTF8.self)) }
            Button("Host") { copy(flow.host) }
        }
        .disabled(flow.isTunnel)
        Button("Save Response…") { save(FlowFormatter.responseBody(of: flow)) }
            .disabled(flow.responseBody.isEmpty)
        Divider()
        Button("Repeat") { actions.repeatFlow(flow) }.disabled(flow.isTunnel)
        Button("Edit and Repeat…") { actions.editAndRepeat(flow) }.disabled(flow.isTunnel)
        Menu("Rule from This Request") {
            Button("Mock Response…") { actions.mock(flow) }
            Button("Respond with a File…") { actions.mapToFile(flow) }
            Button("Delay…") { actions.delay(flow) }
            Button("Block") { actions.block(flow) }
        }
        .disabled(flow.isTunnel)
        Divider()
        Button("Show Only \(flow.appName)") { model.filter.apps = [flow.appName] }
        Button("Search for \(flow.host)") { model.filter.query = flow.host }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func save(_ data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = FlowFormatter.suggestedFileName(for: flow)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? data.write(to: url)
        }
    }
}


/// Latency, download and upload speed of a network of the user's own making.
private struct CustomConditionsView: View {
    let apply: (NetworkConditions) -> Void
    @State private var latency: String
    @State private var down: String
    @State private var up: String
    @State private var offline: Bool

    init(initial: NetworkConditions, apply: @escaping (NetworkConditions) -> Void) {
        self.apply = apply
        _latency = State(initialValue: initial.latencyMs > 0 ? String(initial.latencyMs) : "")
        _down = State(initialValue: initial.downKbps > 0 ? String(initial.downKbps) : "")
        _up = State(initialValue: initial.upKbps > 0 ? String(initial.upKbps) : "")
        _offline = State(initialValue: initial.offline)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom network").font(.headline)
            field("Latency", "ms", $latency)
            field("Download", "kbps", $down)
            field("Upload", "kbps", $up)
            Toggle("No connection", isOn: $offline).toggleStyle(.checkbox)
            Text("Empty means no limit.").font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Apply") {
                    apply(NetworkConditions(name: "Custom", latencyMs: Int(latency) ?? 0, downKbps: Int(down) ?? 0,
                                            upKbps: Int(up) ?? 0, offline: offline))
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14).frame(width: 260)
    }

    private func field(_ title: String, _ unit: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(title).frame(width: 70, alignment: .leading)
            TextField("", text: value).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
            Text(unit).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
        }
    }
}
