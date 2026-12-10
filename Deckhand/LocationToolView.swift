import AppKit
import DeckhandCore
import SwiftUI
import UniformTypeIdentifiers

private let gpxType = UTType(filenameExtension: "gpx") ?? .xml

/// The Location tool of the tools column: a map to choose a place or draw a route on, and what it takes to play it on the devices
/// (speed, pause, repeat, a GPX file and the history of the ones that were imported). It is a card like the others, so the log
/// or the network panel can stay open beside it.
struct LocationToolView: View {
    let targets: [Device]
    let model: LocationViewModel

    @AppStorage("locationMapTall") private var tall = false
    @State private var dropTargeted = false
    @State private var width: CGFloat = 0

    /// Wide enough for the map and the controls side by side.
    private var isWide: Bool { width >= 640 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if isWide {
                HStack(alignment: .top, spacing: 12) {
                    mapCard(height: tall ? 620 : 420)
                    LocationControls(model: model, targets: targets).frame(width: 300)
                }
            } else {
                mapCard(height: tall ? 460 : 270)
                LocationControls(model: model, targets: targets)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            guard let file = urls.first(where: { $0.pathExtension.lowercased() == "gpx" }) else { return false }
            Task { await model.importGPX(at: file) }
            return true
        } isTargeted: { dropTargeted = $0 }
        .onChange(of: TargetsKey(devices: targets), initial: true) { _, _ in model.setTargets(targets) }
    }

    private func mapCard(height: CGFloat) -> some View {
        map
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(dropTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                                                                    lineWidth: dropTargeted ? 3 : 1))
    }

    private var header: some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            Picker("", selection: $model.mode) {
                Text("Place").tag(LocationMode.point)
                Text("Route").tag(LocationMode.route)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
            .help("Set one position, or draw a route and play it")
            Spacer()
            PanelHeaderButton(symbol: tall ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                              help: tall ? "A shorter map" : "A taller map") { tall.toggle() }
        }
    }

    private var map: some View {
        ZStack(alignment: .top) {
            LocationMapView(model: model, state: model.mapState)
            HStack(alignment: .top, spacing: 6) {
                LocationSearchField(model: model)
                Spacer(minLength: 0)
                mapButtons
            }
            .padding(6)
        }
        .frame(maxWidth: .infinity)
    }

    private var mapButtons: some View {
        @Bindable var model = model
        return HStack(spacing: 4) {
            if model.path != nil || !model.waypoints.isEmpty {
                mapButton("arrow.up.left.and.down.right.magnifyingglass", help: "Show the whole route") { model.requestFit() }
            }
            if let place = model.pin ?? model.current?.point {
                mapButton("scope", help: "Go to the position") { model.show(place, zoom: nil) }
            }
            Menu {
                Picker("Map style", selection: $model.mapStyle) {
                    Text("Liberty").tag("liberty")
                    Text("Bright").tag("bright")
                    Text("Positron (light grey)").tag("positron")
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "map")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 26, height: 26)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .help("Map style")
        }
    }

    private func mapButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.plain)
            .frame(width: 26, height: 26)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .help(help)
    }
}

private struct TargetsKey: Hashable {
    struct Entry: Hashable {
        let id: String
        let running: Bool
    }

    let entries: [Entry]

    init(devices: [Device]) { entries = devices.map { Entry(id: $0.id, running: $0.state == .running) } }
}

// MARK: Search

/// Finds a place by name, or takes a position that was pasted, and goes there.
private struct LocationSearchField: View {
    let model: LocationViewModel
    @State private var query = ""
    @State private var results: [Place] = []
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @FocusState private var focused: Bool

    private var pasted: GeoPoint? { GeoPoint.parse(query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search a place or paste a position", text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(submit)
                    .onChange(of: query) { _, _ in search() }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            if focused || !results.isEmpty {
                if let pasted {
                    row(title: pasted.text, detail: "Position", point: pasted)
                }
                ForEach(results) { place in row(title: place.name, detail: place.detail, point: place.point) }
                if let failure {
                    Text(failure).font(.system(size: 10)).foregroundStyle(.red).padding(.horizontal, 6)
                }
            }
        }
        .frame(maxWidth: 230, alignment: .leading)
    }

    private func row(title: String, detail: String, point: GeoPoint) -> some View {
        Button { choose(point) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }

    /// A place is chosen as a click on it would: the position of the device for a place, a stop for a route.
    private func choose(_ point: GeoPoint) {
        model.show(point)
        if model.mode == .point {
            Task { await model.setPoint(point) }
        } else {
            model.addWaypoint(point)
        }
        query = ""
        results = []
        failure = nil
        focused = false
    }

    private func submit() {
        if let pasted {
            choose(pasted)
        } else if let first = results.first {
            choose(first.point)
        }
    }

    private func search() {
        task?.cancel()
        failure = nil
        guard pasted == nil, query.trimmingCharacters(in: .whitespaces).count >= 3 else {
            results = []
            return
        }
        let text = query, near = model.mapCenter
        task = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            do {
                let found = try await PlaceSearch().search(text, near: near)
                guard !Task.isCancelled else { return }
                results = found
                failure = found.isEmpty ? "Nothing found" : nil
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                failure = error.localizedDescription
            }
        }
    }
}

// MARK: Controls

/// Everything under the map.
private struct LocationControls: View {
    let model: LocationViewModel
    let targets: [Device]

    private var drivable: [Device] {
        targets.filter { $0.state == .running && DeviceTool.location(latitude: 0, longitude: 0).isSupported(for: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            devices
            if model.mode == .point {
                LocationPlaceControls(model: model)
            } else {
                LocationRouteControls(model: model)
                LocationPlaybackControls(model: model)
                LocationHistoryControls(model: model)
            }
            LocationOptionsControls(model: model)
            if let message = model.message { messageRow(message) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var devices: some View {
        Group {
            if drivable.isEmpty {
                Label(targets.isEmpty ? "No device" : "Start a simulator or an emulator to move it",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                Label(drivable.map(\.name).joined(separator: ", "), systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11))
        .lineLimit(2)
    }

    private func messageRow(_ message: DeviceToolsViewModel.Message) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(message.isError ? Color.red : Color.green)
            Text(message.text).font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.dismissMessage() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }
}

private struct SectionTitle: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
    }
}

// MARK: Place

private struct LocationPlaceControls: View {
    let model: LocationViewModel
    @State private var text = ""
    @State private var altitude = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Position")
            HStack {
                TextField("Latitude, longitude", text: $text)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .onSubmit(apply)
                ToolButton(title: "Set", systemImage: "location.fill", action: apply)
                    .disabled(GeoPoint.parse(text) == nil)
            }
            if let pin = model.pin {
                HStack(spacing: 6) {
                    Text(pin.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pin.text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Copy the position")
                }
            }
            HStack {
                ToolButton(title: "Send Again", systemImage: "arrow.clockwise") { Task { await model.sendPin() } }
                    .disabled(model.pin == nil)
                    .help("Give the last position to the devices again")
                ToolButton(title: "Clear") { Task { await model.clear() } }
                    .help("iOS simulators go back to no location; an Android emulator keeps its last position")
            }
            Hint("Click the map to move the devices there, or drag the pin. Paste a position, or search a name, above the map.")
        }
        .onChange(of: model.pin, initial: true) { _, pin in
            if let pin { text = pin.text }
        }
    }

    private func apply() {
        guard let point = GeoPoint.parse(text) else { return }
        model.show(point, zoom: nil)
        Task { await model.setPoint(point) }
    }
}

// MARK: Route

private struct LocationRouteControls: View {
    let model: LocationViewModel

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Route")
            Picker("", selection: $model.profile) {
                ForEach(RoutingProfile.allCases, id: \.self) { profile in
                    Label(profile.title, systemImage: profile.symbol).tag(profile)
                }
            }
            .labelsHidden().controlSize(.small)
            .disabled(model.origin != .drawn)
            .help("How the route finds its way between the places (Valhalla, on OpenStreetMap roads)")
            summary
            if model.origin == .drawn, !model.waypoints.isEmpty { waypointList }
            HStack {
                ToolButton(title: "Reverse", systemImage: "arrow.left.arrow.right") { model.reverseRoute() }
                    .disabled(model.path == nil)
                ToolButton(title: "Clear", systemImage: "trash") { model.clearRoute() }
                    .disabled(model.path == nil && model.waypoints.isEmpty)
            }
            if model.origin == .drawn, model.waypoints.isEmpty {
                Hint("Click the map to add the places the route goes through. Drag one to move it, double-click it to remove it.")
            }
        }
    }

    @ViewBuilder
    private var summary: some View {
        switch model.routing {
        case .loading:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Finding the way…").font(.system(size: 11)).foregroundStyle(.secondary) }
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 4) {
                Text(reason).font(.system(size: 11)).foregroundStyle(.red)
                HStack {
                    ToolButton(title: "Try Again", systemImage: "arrow.clockwise") { model.reroute() }
                    if model.profile != .straight {
                        ToolButton(title: "Straight Lines") { model.profile = .straight }
                    }
                }
            }
        case .idle:
            if let path = model.path {
                VStack(alignment: .leading, spacing: 2) {
                    if let name = model.routeName {
                        Label(name, systemImage: "doc.text").font(.system(size: 12, weight: .medium)).lineLimit(1)
                    }
                    Text(summaryText(path)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func summaryText(_ path: RoutePath) -> String {
        var parts = [LocationViewModel.distanceText(path.length)]
        if let duration = model.routeDuration { parts.append(LocationViewModel.durationText(duration)) }
        parts.append("\(path.points.count) points")
        return parts.joined(separator: " · ")
    }

    private var waypointList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(model.waypoints.enumerated()), id: \.offset) { index, point in
                HStack(spacing: 6) {
                    Text(label(index)).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(index == 0 ? Color.green : index == model.waypoints.count - 1 ? Color.black : Color.blue))
                    Text(point.text).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                    Spacer(minLength: 0)
                    Button { model.show(point, zoom: nil) } label: { Image(systemName: "scope") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Show on the map")
                    Button { model.removeWaypoint(index) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove this place")
                }
            }
        }
    }

    private func label(_ index: Int) -> String {
        index == 0 ? "A" : index == model.waypoints.count - 1 ? "B" : "\(index)"
    }
}

// MARK: Playback

private struct LocationPlaybackControls: View {
    let model: LocationViewModel
    @State private var scrubbing: Double?

    private static let factors: [Double] = [0.25, 0.5, 1, 2, 5, 10, 25, 50, 100]
    private static let speeds: [(String, Double)] = [("Walk", 5), ("Run", 10), ("Bicycle", 18), ("Town", 30), ("Road", 50),
                                                     ("Fast road", 90), ("Motorway", 130)]

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Play")
            transport
            progress
            HStack {
                Text("Speed").font(.system(size: 11)).foregroundStyle(.secondary)
                Picker("", selection: $model.pace) {
                    Text("Fixed").tag(PaceChoice.fixed)
                    Text(model.origin == .drawn ? "Road speeds" : "Recorded").tag(PaceChoice.recorded)
                        .help("The speed of the file, or of each road")
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                .disabled(!model.hasRecordedPace)
            }
            if model.pace == .fixed || !model.hasRecordedPace {
                HStack(spacing: 6) {
                    TextField("km/h", value: $model.fixedSpeed, format: .number.precision(.fractionLength(0...1)))
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 64)
                    Text("km/h").font(.system(size: 11)).foregroundStyle(.secondary)
                    Menu("Presets") {
                        ForEach(Self.speeds, id: \.1) { entry in
                            Button("\(entry.0) · \(Int(entry.1)) km/h") { model.fixedSpeed = entry.1 }
                        }
                        Divider()
                        Button("Usual for \(model.profile.title.lowercased())") { model.fixedSpeed = model.profile.typicalSpeed }
                    }
                    .menuStyle(.borderlessButton).controlSize(.small).fixedSize()
                }
            }
            HStack {
                Text("Faster").font(.system(size: 11)).foregroundStyle(.secondary)
                Picker("", selection: $model.speedFactor) {
                    // a factor kept from before (or set by an assistant) that is not a preset still shows
                    ForEach(Self.factors.contains(model.speedFactor) ? Self.factors : (Self.factors + [model.speedFactor]).sorted(), id: \.self) {
                        Text(factorText($0)).tag($0)
                    }
                }
                .labelsHidden().controlSize(.small).fixedSize()
                .help("Plays the route faster than it is, or slower. The device is told the speed it would have")
            }
        }
    }

    private func factorText(_ factor: Double) -> String {
        String(format: "%g×", factor)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            Button {
                Task { await model.seek(to: 0) }
            } label: { Image(systemName: "backward.end.fill") }
                .help("Go to the start")
            if model.playback == .playing {
                Button { model.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                    .keyboardShortcut(.space, modifiers: [])
            } else {
                Button { Task { await model.play() } } label: {
                    Label(model.playback == .paused ? "Resume" : "Play", systemImage: "play.fill")
                }
                .disabled(!model.isPlayable)
            }
            Button { model.stop() } label: { Image(systemName: "stop.fill") }
                .disabled(model.playback == .idle)
                .help("Stop, and go back to the start")
            Spacer(minLength: 0)
            if model.playback == .finished { Text("Finished").font(.system(size: 11)).foregroundStyle(.secondary) }
        }
        .buttonStyle(.bordered).controlSize(.small)
    }

    @ViewBuilder
    private var progress: some View {
        let fraction = scrubbing ?? model.current?.fraction ?? 0
        VStack(alignment: .leading, spacing: 3) {
            Slider(value: Binding(get: { fraction }, set: { scrubbing = $0 }), in: 0...1) { editing in
                if !editing, let value = scrubbing {
                    scrubbing = nil
                    Task { await model.seek(to: value) }
                }
            }
            .controlSize(.small)
            .disabled(!model.isPlayable)
            if let current = model.current {
                Text(readout(current)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private func readout(_ sample: PlaybackSample) -> String {
        let speed = String(format: "%.0f km/h", Geo.kilometresPerHour(fromMetresPerSecond: sample.speed))
        let remaining = max((model.path?.length ?? 0) - sample.distance, 0)
        return "\(speed) · \(String(format: "%.0f°", sample.bearing)) · \(LocationViewModel.distanceText(remaining)) left\n\(sample.point.text)"
    }
}

// MARK: History

private struct LocationHistoryControls: View {
    let model: LocationViewModel
    @State private var naming = false
    @State private var name = ""
    @State private var renaming: RouteHistoryEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("GPX")
            HStack {
                ToolButton(title: "Import…", systemImage: "square.and.arrow.down") { importFile() }
                ToolButton(title: "Save…", systemImage: "bookmark") {
                    name = model.routeName ?? ""
                    naming = true
                }
                .disabled(model.path == nil)
                .help("Keep this route in the history")
                .popover(isPresented: $naming, arrowEdge: .bottom) { savePopover }
                ToolButton(title: "Export…", systemImage: "square.and.arrow.up") { exportFile() }
                    .disabled(model.path == nil)
            }
            if model.history.isEmpty {
                Hint("Routes you import (or drop here) as GPX files are kept, to play again.")
            } else {
                historyList
            }
        }
        .popover(item: $renaming, arrowEdge: .bottom) { entry in renamePopover(entry) }
    }

    private var historyList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.history) { entry in
                Button { model.open(entry) } label: { row(entry) }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Open") { model.open(entry) }
                        Button("Rename…") { name = entry.name; renaming = entry }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: LocationStore.defaultDirectory + "/routes/\(entry.id).gpx")]) }
                        Divider()
                        Button("Remove from History", role: .destructive) { model.removeFromHistory(entry) }
                    }
            }
            Button("Clear History", role: .destructive) { model.clearHistory() }
                .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.secondary).padding(.top, 6)
        }
    }

    private func row(_ entry: RouteHistoryEntry) -> some View {
        let isOpen = model.origin == .file(id: entry.id)
        return HStack(spacing: 6) {
            Image(systemName: entry.kind == .imported ? "doc.text" : "bookmark.fill")
                .foregroundStyle(isOpen ? Color.accentColor : .secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).font(.system(size: 12, weight: isOpen ? .semibold : .regular)).lineLimit(1)
                Text(detail(entry)).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func detail(_ entry: RouteHistoryEntry) -> String {
        var parts = [LocationViewModel.distanceText(entry.distance)]
        if let duration = entry.duration { parts.append(LocationViewModel.durationText(duration)) }
        if entry.hasPace { parts.append("has speeds") }
        parts.append(entry.addedAt.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    private var savePopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keep this route").font(.system(size: 12, weight: .semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).frame(width: 220).onSubmit(save)
            HStack {
                Spacer()
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    private func renamePopover(_ entry: RouteHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rename").font(.system(size: 12, weight: .semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).frame(width: 220)
                .onSubmit { model.rename(entry, to: name); renaming = nil }
            HStack {
                Spacer()
                Button("Rename") { model.rename(entry, to: name); renaming = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    private func save() {
        _ = model.saveRoute(named: name)
        naming = false
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [gpxType]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a GPX file to play"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.importGPX(at: url) }
        }
    }

    private func exportFile() {
        guard let data = model.gpxData(name: nil) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [gpxType]
        panel.nameFieldStringValue = (model.routeName ?? "Route") + ".gpx"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: Options

private struct LocationOptionsControls: View {
    let model: LocationViewModel
    @State private var expanded = false

    var body: some View {
        @Bindable var model = model
        DisclosureGroup("Options", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if model.mode == .route {
                    row("Repeat") {
                        Picker("", selection: $model.repeatMode) {
                            Text("Once").tag(RoutePlayer.Repeat.once)
                            Text("Loop").tag(RoutePlayer.Repeat.loop)
                            Text("Back and forth").tag(RoutePlayer.Repeat.backAndForth)
                        }
                        .labelsHidden().controlSize(.small).fixedSize()
                    }
                    row("Update every") {
                        Picker("", selection: $model.interval) {
                            ForEach([0.5, 1, 2, 5], id: \.self) { Text(String(format: "%g s", $0)).tag($0) }
                        }
                        .labelsHidden().controlSize(.small).fixedSize()
                    }
                    Toggle("Keep the map on the device", isOn: $model.followsDevice).toggleStyle(.checkbox).controlSize(.small)
                }
                row("GPS noise") {
                    Picker("", selection: $model.noise) {
                        Text("None").tag(0.0)
                        ForEach([3.0, 5.0, 10.0, 25.0, 50.0], id: \.self) { Text(String(format: "%g m", $0)).tag($0) }
                    }
                    .labelsHidden().controlSize(.small).fixedSize()
                    .help("Makes each position a little wrong, the way a real receiver is")
                }
                row("Altitude") {
                    TextField("m", value: $model.altitude, format: .number.precision(.fractionLength(0...1)))
                        .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 64)
                    Text("m").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Hint("Android emulators get the speed and height, iOS simulators only the position.")
            }
            .padding(.top, 6)
        }
        .font(.system(size: 11, weight: .semibold))
    }

    private func row(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            content()
        }
        .font(.system(size: 11, weight: .regular))
    }
}
