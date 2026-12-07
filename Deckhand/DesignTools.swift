import AppKit
import DeckhandCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum DesignReader {
    static let screen = DeviceScreen(locateSDK: { Preferences.locateSDK() })
    static let store = DesignStore()
}

/// What a designer does with a device: lays a mock-up over it, puts a grid on it, measures it, and reads colours off it. The
/// overlay and the grid are kept for each device; a measuring tool is on for one device at a time.
@MainActor
@Observable
final class DesignToolsViewModel {
    enum Tool: String, CaseIterable, Identifiable {
        case ruler, elements, picker
        var id: String { rawValue }

        var title: String {
            switch self {
            case .ruler: "Ruler"
            case .elements: "Spacing"
            case .picker: "Colours"
            }
        }

        var symbol: String {
            switch self {
            case .ruler: "ruler"
            case .elements: "rectangle.split.3x1"
            case .picker: "eyedropper"
            }
        }

        var help: String {
            switch self {
            case .ruler: "Drag on the screen to measure it, in pixels and in points or dp"
            case .elements: "Point at an element to see its margins, click it and point at another to see the distance between them"
            case .picker: "Point at the screen to read the colour of a pixel; click to keep it"
            }
        }
    }

    struct Swatch: Identifiable, Equatable {
        let id = UUID()
        let color: DesignColor
        let x: Int
        let y: Int
    }

    private let store: DesignStore
    private let screen: DeviceScreen
    private var cache: [String: DesignSettings] = [:]

    /// The tool that is on, and the device it is on.
    private(set) var tool: Tool?
    private(set) var toolDeviceId: String?
    private(set) var metrics: [String: DisplayMetrics] = [:]
    private(set) var insets: [String: DeviceInsets] = [:]
    private var insetsKeys: [String: String] = [:]
    private(set) var isLoading = false
    private(set) var message: String?

    // the ruler
    private(set) var measurements: [Redline.Rect] = []
    var drawing: Redline.Rect?

    // spacing
    private(set) var tree: ScreenTree?
    private(set) var anchor: ScreenElement?
    var hovered: ScreenElement?

    // colours
    private(set) var pixels: PixelImage?
    private(set) var swatches: [Swatch] = []
    var cursor: (x: Int, y: Int)?

    private var images: [String: (date: Date, image: NSImage)] = [:]

    init(store: DesignStore = DesignReader.store, screen: DeviceScreen = DesignReader.screen) {
        self.store = store
        self.screen = screen
    }

    // MARK: Overlay and grid

    func settings(for device: Device) -> DesignSettings {
        if let known = cache[device.id] { return known }
        let loaded = store.settings(for: device.id)
        cache[device.id] = loaded
        return loaded
    }

    func update(_ device: Device, _ change: (inout DesignSettings) -> Void) {
        var settings = self.settings(for: device)
        change(&settings)
        cache[device.id] = settings
        store.set(settings, for: device.id)
    }

    /// The mock-up of a device as a picture, read again when the file changes.
    func overlayImage(for device: Device) -> NSImage? {
        guard let path = settings(for: device).overlay?.path else { return nil }
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? nil
        if let known = images[path], known.date == modified { return known.image }
        guard let image = NSImage(contentsOfFile: path) else { return nil }
        images[path] = (modified ?? .distantPast, image)
        return image
    }

    func chooseOverlay(for device: Device) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .webP]
        panel.allowsMultipleSelection = false
        panel.message = "Choose the picture of the design to put over \(device.name)"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        update(device) { settings in
            var overlay = DesignSettings.Overlay(path: url.path)
            // a mock-up of the screen is as wide as it: matched by width, from the top
            overlay.fit = .width
            settings.overlay = overlay
        }
    }

    func nudge(_ device: Device, dx: Double, dy: Double) {
        update(device) { $0.overlay?.offsetX += dx; $0.overlay?.offsetY += dy }
    }

    // MARK: Metrics

    func metrics(for device: Device) -> DisplayMetrics? { metrics[device.id] }

    func loadMetrics(for device: Device) async {
        guard metrics[device.id] == nil, device.state == .running else { return }
        if let loaded = try? await screen.metrics(device) { metrics[device.id] = loaded }
    }

    func insets(for device: Device) -> DeviceInsets? { insets[device.id] }

    /// The bars and cutouts as the device is turned now, read again when it turns (or when asked).
    func loadInsets(for device: Device, landscape: Bool, force: Bool = false) async {
        guard device.state == .running else { return }
        let key = landscape ? "landscape" : "portrait"
        guard force || insetsKeys[device.id] != key || insets[device.id] == nil else { return }
        insetsKeys[device.id] = key
        insets[device.id] = try? await screen.insets(device, landscape: landscape)
    }

    // MARK: Tools

    func isOn(_ tool: Tool, for device: Device) -> Bool { self.tool == tool && toolDeviceId == device.id }

    func isActive(on device: Device) -> Bool { tool != nil && toolDeviceId == device.id }

    func toggle(_ tool: Tool, on device: Device) {
        if isOn(tool, for: device) {
            stop()
        } else {
            Task { await start(tool, on: device) }
        }
    }

    func start(_ tool: Tool, on device: Device) async {
        stop()
        self.tool = tool
        toolDeviceId = device.id
        await loadMetrics(for: device)
        await refresh(on: device)
    }

    func stop() {
        tool = nil
        toolDeviceId = nil
        drawing = nil
        tree = nil
        anchor = nil
        hovered = nil
        pixels = nil
        cursor = nil
        message = nil
        isLoading = false
    }

    /// Takes the screen again: the colours and the elements are those of the moment it was taken.
    func refresh(on device: Device) async {
        guard let tool, toolDeviceId == device.id else { return }
        isLoading = true
        message = nil
        defer { isLoading = false }
        do {
            switch tool {
            case .ruler: break
            case .elements:
                tree = try await screen.tree(device)
                anchor = nil
                hovered = nil
            case .picker:
                pixels = try await screen.pixels(device)
            }
        } catch {
            message = ErrorMessage.friendly(error)
        }
    }

    func finishMeasuring() {
        guard var rect = drawing else { return }
        drawing = nil
        rect.width = rect.width.rounded()
        rect.height = rect.height.rounded()
        guard rect.width >= 1 || rect.height >= 1 else { return }
        measurements.append(rect)
        if measurements.count > 6 { measurements.removeFirst() }
    }

    func clearMeasurements() {
        measurements = []
        drawing = nil
        anchor = nil
        swatches = []
    }

    // elements

    /// The element at a point of the screen in pixels: the smallest one there.
    func element(atX x: Int, y: Int) -> ScreenElement? {
        tree?.elements.filter { $0.width > 0 && $0.height > 0 && x >= $0.x && x < $0.x + $0.width && y >= $0.y && y < $0.y + $0.height }
            .min { $0.width * $0.height < $1.width * $1.height }
    }

    func select(atX x: Int, y: Int) {
        anchor = element(atX: x, y: y)
    }

    // colours

    func color(atX x: Int, y: Int) -> DesignColor? { pixels?.color(atX: x, y: y) }

    func keepColor(atX x: Int, y: Int) {
        guard let color = color(atX: x, y: y) else { return }
        swatches.append(Swatch(color: color, x: x, y: y))
        if swatches.count > 8 { swatches.removeFirst() }
        copy(color.hex)
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func remove(_ swatch: Swatch) { swatches.removeAll { $0 == swatch } }
}

// MARK: - Over the mirror

/// What stands over the picture of a device for a designer: the mock-up, the grid, and the tool that is on.
struct DesignOverlay: View {
    let device: Device
    let controller: MirrorController
    @Environment(DesignToolsViewModel.self) private var design

    var body: some View {
        let settings = design.settings(for: device)
        let wantsAnything = settings.overlay != nil || settings.grid.isVisible || settings.showsInsets || design.isActive(on: device)
        let blends = settings.overlay.map { $0.difference && $0.isVisible } ?? false
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: blends, initial: true) { _, on in if !on { controller.difference = nil } }
        if wantsAnything, let picture = controller.displaySize, picture.width > 0, picture.height > 0 {
            GeometryReader { geometry in
                let layout = Layout(picture: picture, area: geometry.size, metrics: design.metrics(for: device), tree: design.tree)
                ZStack(alignment: .topLeading) {
                    if let overlay = settings.overlay, overlay.isVisible, let image = design.overlayImage(for: device) {
                        overlayImage(overlay, image: image, layout: layout)
                    }
                    if settings.grid.isVisible { gridLines(settings.grid, layout: layout) }
                    if settings.showsInsets, let insets = design.insets(for: device) { insetGuides(insets, layout: layout) }
                    if design.isActive(on: device) { toolLayer(layout: layout) }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .clipped()
            }
            .allowsHitTesting(design.isActive(on: device))
            .task(id: device.id) { await design.loadMetrics(for: device) }
            // the insets of the device as it is turned: read again when the picture turns
            .task(id: "\(device.id)|\(picture.width > picture.height)|\(settings.showsInsets)") {
                if settings.showsInsets { await design.loadInsets(for: device, landscape: picture.width > picture.height) }
            }
        }
    }

    /// Where pixels of the screen are on the view.
    struct Layout {
        /// The picture, shrunk to fit and centred, in view points.
        let fit: CGRect
        /// The screen in pixels, turned the way the picture is.
        let screen: CGSize
        let metrics: DisplayMetrics?

        init(picture: CGSize, area: CGSize, metrics: DisplayMetrics?, tree: ScreenTree?) {
            fit = ViewHighlightOverlay.fit(picture, in: area)
            var size = CGSize(width: metrics?.size.width ?? tree?.size.width ?? Int(picture.width),
                              height: metrics?.size.height ?? tree?.size.height ?? Int(picture.height))
            // the size a device gives is upright; the picture is as the device is turned
            if (size.width > size.height) != (picture.width > picture.height) { size = CGSize(width: size.height, height: size.width) }
            screen = size
            self.metrics = metrics
        }

        /// View points in a pixel of the screen.
        var k: CGFloat { screen.width > 0 ? fit.width / screen.width : 1 }

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: fit.minX + x * k, y: fit.minY + y * k) }

        func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: fit.minX + x * k, y: fit.minY + y * k, width: width * k, height: height * k)
        }

        func pixel(_ location: CGPoint) -> (x: Int, y: Int) {
            (Int(((location.x - fit.minX) / k).rounded(.down)), Int(((location.y - fit.minY) / k).rounded(.down)))
        }

        func describe(_ pixels: Double) -> String {
            metrics?.describe(pixels: Int(pixels.rounded())) ?? "\(Int(pixels.rounded())) px"
        }
    }

    // MARK: Overlay image and grid

    @ViewBuilder
    private func overlayImage(_ overlay: DesignSettings.Overlay, image: NSImage, layout: Layout) -> some View {
        let frame = OverlayLayout.frame(of: overlay, imageWidth: image.size.width, imageHeight: image.size.height,
                                        screenWidth: layout.screen.width, screenHeight: layout.screen.height)
        let rect = layout.rect(frame.x, frame.y, frame.width, frame.height)
        // in the difference mode the picture is a layer of the mirror, which is where it can be blended with the video: this only says
        // where it goes
        if overlay.difference {
            Color.clear
                .onChange(of: DifferenceKey(path: overlay.path, rect: rect, opacity: overlay.opacity), initial: true) { _, key in
                    controller.difference = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        .map { MirrorDifference(id: differenceId(for: key.path), image: $0, rect: key.rect, opacity: Float(key.opacity)) }
                }
        } else {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: rect.width, height: rect.height)
                .opacity(overlay.opacity)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
        }
    }

    private struct DifferenceKey: Equatable {
        let path: String
        let rect: CGRect
        let opacity: Double
    }

    /// The same picture keeps its identity while it is moved, so the layer is not given its contents again.
    private func differenceId(for path: String) -> UUID {
        if let current = controller.difference, controller.differencePath == path { return current.id }
        controller.differencePath = path
        return UUID()
    }

    private func gridLines(_ grid: DesignSettings.Grid, layout: Layout) -> some View {
        Canvas { context, _ in
            let scale = layout.metrics?.scale ?? 1
            let step = max(grid.spacing * scale * layout.k, 2)
            var lines = Path()
            if grid.spacing > 0 {
                var x = layout.fit.minX
                while x <= layout.fit.maxX + 0.5 {
                    lines.move(to: CGPoint(x: x, y: layout.fit.minY))
                    lines.addLine(to: CGPoint(x: x, y: layout.fit.maxY))
                    x += step
                }
                var y = layout.fit.minY
                while y <= layout.fit.maxY + 0.5 {
                    lines.move(to: CGPoint(x: layout.fit.minX, y: y))
                    lines.addLine(to: CGPoint(x: layout.fit.maxX, y: y))
                    y += step
                }
            }
            context.stroke(lines, with: .color(.cyan.opacity(0.28)), lineWidth: 0.5)
            var guides = Path()
            if grid.margin > 0 {
                let inset = grid.margin * scale * layout.k
                for x in [layout.fit.minX + inset, layout.fit.maxX - inset] {
                    guides.move(to: CGPoint(x: x, y: layout.fit.minY))
                    guides.addLine(to: CGPoint(x: x, y: layout.fit.maxY))
                }
            }
            if grid.showsCenter {
                guides.move(to: CGPoint(x: layout.fit.midX, y: layout.fit.minY))
                guides.addLine(to: CGPoint(x: layout.fit.midX, y: layout.fit.maxY))
                guides.move(to: CGPoint(x: layout.fit.minX, y: layout.fit.midY))
                guides.addLine(to: CGPoint(x: layout.fit.maxX, y: layout.fit.midY))
            }
            context.stroke(guides, with: .color(.pink.opacity(0.75)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        .allowsHitTesting(false)
    }

    // MARK: Insets

    /// The bars the system draws, the holes in the screen, and the safe area that is left, over the screen.
    private func insetGuides(_ insets: DeviceInsets, layout: Layout) -> some View {
        let safe = insets.safeArea
        return ZStack(alignment: .topLeading) {
            ForEach(Array(insets.bars.enumerated()), id: \.offset) { _, bar in
                let rect = layout.rect(bar.rect.x, bar.rect.y, bar.rect.width, bar.rect.height)
                let isKeyboard = bar.name == "Keyboard"
                Rectangle()
                    .fill((isKeyboard ? Color.purple : Color.orange).opacity(0.22))
                    .overlay(Rectangle().strokeBorder((isKeyboard ? Color.purple : Color.orange).opacity(0.8), lineWidth: 0.5))
                    .frame(width: rect.width, height: rect.height)
                    .overlay {
                        if min(rect.width, rect.height) >= 14 {
                            Text(rect.width >= rect.height ? "\(bar.name) · \(layout.describe(bar.rect.height))"
                                                           : "\(bar.name) · \(layout.describe(bar.rect.width))")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                                .shadow(color: .black, radius: 1)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .rotationEffect(rect.width >= rect.height ? .zero : .degrees(-90))
                                .fixedSize()
                        }
                    }
                    .offset(x: rect.minX, y: rect.minY)
            }
            ForEach(Array(insets.cutouts.enumerated()), id: \.offset) { _, hole in
                let rect = layout.rect(hole.rect.x, hole.rect.y, hole.rect.width, hole.rect.height)
                RoundedRectangle(cornerRadius: min(rect.width, rect.height) / 2)
                    .strokeBorder(Color.pink, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
            }
            // what is left: where content can go
            let area = layout.rect(safe.x, safe.y, safe.width, safe.height)
            Rectangle()
                .strokeBorder(Color.green, style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                .frame(width: area.width, height: area.height)
                .offset(x: area.minX, y: area.minY)
            label("Safe area \(layout.describe(safe.width)) × \(layout.describe(safe.height))",
                  at: CGPoint(x: area.midX, y: area.minY + 12), tint: .green)
        }
        .allowsHitTesting(false)
    }

    // MARK: Tools

    @ViewBuilder
    private func toolLayer(layout: Layout) -> some View {
        ZStack(alignment: .topLeading) {
            switch design.tool {
            case .ruler: ruler(layout: layout)
            case .elements: spacing(layout: layout)
            case .picker: picker(layout: layout)
            case nil: EmptyView()
            }
            toolBar
        }
    }

    private var toolBar: some View {
        HStack(spacing: 8) {
            if design.isLoading { ProgressView().controlSize(.small) }
            Text(design.message ?? design.tool?.help ?? "")
                .font(.system(size: 11))
                .lineLimit(2)
            Button("Refresh") { Task { await design.refresh(on: device) } }
                .controlSize(.small)
                .help("Take the screen again: what is read is the screen of the moment it was taken")
            Button("Done") { design.stop() }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func label(_ text: String, at point: CGPoint, tint: Color = .red) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(tint, in: RoundedRectangle(cornerRadius: 3))
            .fixedSize()
            .position(x: point.x, y: point.y)
            .allowsHitTesting(false)
    }

    // the ruler

    private func ruler(layout: Layout) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let start = layout.pixel(value.startLocation), end = layout.pixel(value.location)
                        design.drawing = Redline.Rect(x: Double(min(start.x, end.x)), y: Double(min(start.y, end.y)),
                                                      width: Double(abs(end.x - start.x)), height: Double(abs(end.y - start.y)))
                    }
                    .onEnded { _ in design.finishMeasuring() })
            ForEach(Array(design.measurements.enumerated()), id: \.offset) { _, rect in measured(rect, layout: layout, pinned: true) }
            if let rect = design.drawing { measured(rect, layout: layout, pinned: false) }
        }
    }

    private func measured(_ rect: Redline.Rect, layout: Layout, pinned: Bool) -> some View {
        let frame = layout.rect(rect.x, rect.y, rect.width, rect.height)
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.orange.opacity(pinned ? 0.12 : 0.2))
                .overlay(Rectangle().strokeBorder(Color.orange, lineWidth: 1))
                .frame(width: max(frame.width, 1), height: max(frame.height, 1))
                .offset(x: frame.minX, y: frame.minY)
            label("\(layout.describe(rect.width)) × \(layout.describe(rect.height))",
                  at: CGPoint(x: frame.midX, y: frame.maxY + 12), tint: .orange)
        }
        .allowsHitTesting(false)
    }

    // spacing between elements

    private func spacing(layout: Layout) -> some View {
        let screenRect = Redline.Rect(x: 0, y: 0, width: Double(layout.screen.width), height: Double(layout.screen.height))
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let p = layout.pixel(location)
                        design.hovered = design.element(atX: p.x, y: p.y)
                    case .ended: design.hovered = nil
                    }
                }
                .gesture(SpatialTapGesture().onEnded { value in
                    let p = layout.pixel(value.location)
                    design.select(atX: p.x, y: p.y)
                })
            if let anchor = design.anchor { elementBox(anchor, layout: layout, tint: .blue) }
            if let hovered = design.hovered, hovered != design.anchor {
                elementBox(hovered, layout: layout, tint: .red)
                // the distance to the element picked, or to the edges of the screen when none is
                let target = design.anchor.map { Redline.Rect(x: Double($0.x), y: Double($0.y), width: Double($0.width), height: Double($0.height)) }
                    ?? screenRect
                ForEach(Array(Redline.between(target, Redline.Rect(x: Double(hovered.x), y: Double(hovered.y), width: Double(hovered.width),
                                                                   height: Double(hovered.height))).enumerated()), id: \.offset) { _, segment in
                    redline(segment, layout: layout)
                }
            } else if let anchor = design.anchor {
                ForEach(Array(Redline.between(screenRect, Redline.Rect(x: Double(anchor.x), y: Double(anchor.y), width: Double(anchor.width),
                                                                       height: Double(anchor.height))).enumerated()), id: \.offset) { _, segment in
                    redline(segment, layout: layout)
                }
            }
        }
    }

    private func elementBox(_ element: ScreenElement, layout: Layout, tint: Color) -> some View {
        let frame = layout.rect(CGFloat(element.x), CGFloat(element.y), CGFloat(element.width), CGFloat(element.height))
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(tint.opacity(0.14))
                .overlay(Rectangle().strokeBorder(tint, lineWidth: 1))
                .frame(width: max(frame.width, 1), height: max(frame.height, 1))
                .offset(x: frame.minX, y: frame.minY)
            label("\(layout.describe(Double(element.width))) × \(layout.describe(Double(element.height)))",
                  at: CGPoint(x: frame.midX, y: max(frame.minY - 10, 8)), tint: tint)
        }
        .allowsHitTesting(false)
    }

    private func redline(_ segment: Redline.Segment, layout: Layout) -> some View {
        let from = layout.point(CGFloat(segment.fromX), CGFloat(segment.fromY)), to = layout.point(CGFloat(segment.toX), CGFloat(segment.toY))
        return ZStack {
            Path { path in
                path.move(to: from)
                path.addLine(to: to)
            }
            .stroke(Color.red, lineWidth: 1)
            label(layout.describe(segment.length), at: CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2))
        }
        .allowsHitTesting(false)
    }

    // colours

    private func picker(layout: Layout) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location): design.cursor = layout.pixel(location)
                    case .ended: design.cursor = nil
                    }
                }
                .gesture(SpatialTapGesture().onEnded { value in
                    let p = layout.pixel(value.location)
                    design.keepColor(atX: p.x, y: p.y)
                })
            if let cursor = design.cursor, let image = design.pixels, image.contains(x: cursor.x, y: cursor.y) {
                loupe(cursor: cursor, image: image, layout: layout)
            }
        }
    }

    /// The pixels around the pointer, big, with the colour of the one under it.
    private func loupe(cursor: (x: Int, y: Int), image: PixelImage, layout: Layout) -> some View {
        let radius = 5
        let cell: CGFloat = 12
        let grid = image.neighbourhood(aroundX: cursor.x, y: cursor.y, radius: radius)
        let center = image.color(atX: cursor.x, y: cursor.y)
        let at = layout.point(CGFloat(cursor.x) + 0.5, CGFloat(cursor.y) + 0.5)
        return VStack(spacing: 3) {
            Canvas { context, _ in
                for (row, line) in grid.enumerated() {
                    for (column, color) in line.enumerated() {
                        let rect = CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                        context.fill(Path(rect), with: .color(color.map { Color(.sRGB, red: Double($0.red) / 255, green: Double($0.green) / 255,
                                                                                  blue: Double($0.blue) / 255, opacity: 1) } ?? .gray.opacity(0.3)))
                    }
                }
                let middle = CGRect(x: CGFloat(radius) * cell, y: CGFloat(radius) * cell, width: cell, height: cell)
                context.stroke(Path(middle), with: .color(.white), lineWidth: 2)
                context.stroke(Path(middle.insetBy(dx: -1, dy: -1)), with: .color(.black), lineWidth: 1)
            }
            .frame(width: cell * CGFloat(radius * 2 + 1), height: cell * CGFloat(radius * 2 + 1))
            .border(Color.black.opacity(0.6))
            if let center {
                Text("\(center.hex)  \(cursor.x), \(cursor.y)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .shadow(radius: 4)
        .position(x: min(max(at.x + 80, 70), layout.fit.maxX - 70), y: min(max(at.y - 70, 80), layout.fit.maxY - 80))
        .allowsHitTesting(false)
    }
}

// MARK: - The card

/// The Design card of the tools column: the mock-up, the grid, the measuring tools and the colours that were kept.
struct DesignToolsView: View {
    let device: Device
    @Environment(DesignToolsViewModel.self) private var design

    var body: some View {
        let settings = design.settings(for: device)
        VStack(alignment: .leading, spacing: 12) {
            if let metrics = design.metrics(for: device) {
                Hint("\(metrics.size.width) × \(metrics.size.height) px"
                     + (metrics.scale == 1 ? "" : " · \(Int((Double(metrics.size.width) / metrics.scale).rounded())) × \(Int((Double(metrics.size.height) / metrics.scale).rounded())) \(metrics.unit) · scale \(metrics.scaleText)"))
            }
            overlaySection(settings)
            Divider()
            insetsSection(settings)
            Divider()
            gridSection(settings.grid)
            Divider()
            toolsSection
            if !design.swatches.isEmpty { Divider(); swatchesSection }
        }
        .task(id: device.id) { await design.loadMetrics(for: device) }
    }

    // overlay

    @ViewBuilder
    private func overlaySection(_ settings: DesignSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Mock-up over the screen").font(.system(size: 12, weight: .semibold))
                Spacer()
                if settings.overlay != nil {
                    Button("Remove", role: .destructive) { design.update(device) { $0.overlay = nil } }.controlSize(.small)
                }
            }
            if let overlay = settings.overlay {
                Text((overlay.path as NSString).lastPathComponent).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle)
                Toggle("Show it", isOn: binding(\.isVisible, overlay))
                HStack {
                    Text("Opacity").font(.system(size: 11))
                    Slider(value: binding(\.opacity, overlay), in: 0...1)
                }
                Picker("Fit", selection: binding(\.fit, overlay)) {
                    ForEach(DesignSettings.Overlay.Fit.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                Toggle("Show only what differs", isOn: binding(\.difference, overlay))
                    .help("What the picture and the screen have in common is black; what is not the same shows")
                HStack(spacing: 6) {
                    Text("Move").font(.system(size: 11))
                    nudge("arrow.left", dx: -1, dy: 0)
                    nudge("arrow.up", dx: 0, dy: -1)
                    nudge("arrow.down", dx: 0, dy: 1)
                    nudge("arrow.right", dx: 1, dy: 0)
                    Text("\(Int(overlay.offsetX)), \(Int(overlay.offsetY)) px")
                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") { design.update(device) { $0.overlay?.offsetX = 0; $0.overlay?.offsetY = 0; $0.overlay?.scale = 1 } }
                        .controlSize(.small)
                }
                HStack {
                    Text("Scale").font(.system(size: 11))
                    Slider(value: binding(\.scale, overlay), in: 0.5...2)
                    Text(String(format: "%.0f%%", overlay.scale * 100)).font(.system(size: 10, design: .monospaced)).frame(width: 40)
                }
            } else {
                Hint("Put a picture of the design over the live screen, and see where they differ.")
            }
            Button(settings.overlay == nil ? "Choose Image…" : "Choose Another…") { design.chooseOverlay(for: device) }
                .controlSize(.small)
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<DesignSettings.Overlay, Value>, _ overlay: DesignSettings.Overlay) -> Binding<Value> {
        Binding(get: { design.settings(for: device).overlay?[keyPath: keyPath] ?? overlay[keyPath: keyPath] },
                set: { value in design.update(device) { $0.overlay?[keyPath: keyPath] = value } })
    }

    private func nudge(_ symbol: String, dx: Double, dy: Double) -> some View {
        Button { design.nudge(device, dx: dx * stride, dy: dy * stride) } label: { Image(systemName: symbol) }
            .controlSize(.small)
            .help("Move the picture a pixel; hold ⇧ for ten")
    }

    private var stride: Double { NSEvent.modifierFlags.contains(.shift) ? 10 : 1 }

    // insets

    private func insetsSection(_ settings: DesignSettings) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("System bars and safe area", isOn: Binding(get: { settings.showsInsets }, set: { value in design.update(device) { $0.showsInsets = value } }))
                .font(.system(size: 12, weight: .semibold))
                .help("The status bar, the navigation bar or home indicator, a notch or camera hole and the keyboard, with the area that is left")
            if settings.showsInsets {
                if let insets = design.insets(for: device) {
                    let safe = insets.safe
                    Hint("Safe area: top \(describe(safe.top)), bottom \(describe(safe.bottom))"
                         + (safe.left > 0 || safe.right > 0 ? ", left \(describe(safe.left)), right \(describe(safe.right))" : "")
                         + ". From \(insets.source), for the screen as it is turned now.")
                } else {
                    Hint("This device does not say what the system keeps, and its size is not one that is known.")
                }
            } else {
                Hint("Drawn from what the device says (Android) or from the model (iPhone), and turned with the device.")
            }
        }
    }

    private func describe(_ pixels: Double) -> String {
        design.metrics(for: device)?.describe(pixels: Int(pixels.rounded())) ?? "\(Int(pixels.rounded())) px"
    }

    // grid

    @ViewBuilder
    private func gridSection(_ grid: DesignSettings.Grid) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Grid", isOn: Binding(get: { grid.isVisible }, set: { value in design.update(device) { $0.grid.isVisible = value } }))
                .font(.system(size: 12, weight: .semibold))
            if grid.isVisible {
                Stepper(value: Binding(get: { grid.spacing }, set: { value in design.update(device) { $0.grid.spacing = value } }), in: 1...64, step: 1) {
                    Text("Lines every \(DisplayMetrics.trimmed(grid.spacing)) \(design.metrics(for: device)?.unit ?? "px")").font(.system(size: 11))
                }
                Stepper(value: Binding(get: { grid.margin }, set: { value in design.update(device) { $0.grid.margin = value } }), in: 0...64, step: 1) {
                    Text(grid.margin > 0 ? "Margins of \(DisplayMetrics.trimmed(grid.margin))" : "No margin guides").font(.system(size: 11))
                }
                Toggle("Centre lines", isOn: Binding(get: { grid.showsCenter }, set: { value in design.update(device) { $0.grid.showsCenter = value } }))
                    .font(.system(size: 11))
            }
        }
    }

    // measuring

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Measure").font(.system(size: 12, weight: .semibold))
            HStack {
                ForEach(DesignToolsViewModel.Tool.allCases) { tool in
                    Toggle(isOn: Binding(get: { design.isOn(tool, for: device) }, set: { _ in design.toggle(tool, on: device) })) {
                        Label(tool.title, systemImage: tool.symbol)
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help(tool.help)
                }
            }
            HStack {
                Button("Clear") { design.clearMeasurements() }.controlSize(.small)
                    .disabled(design.measurements.isEmpty && design.swatches.isEmpty && design.anchor == nil)
                if design.isActive(on: device) { Button("Done") { design.stop() }.controlSize(.small) }
            }
        }
    }

    private var swatchesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Colours").font(.system(size: 12, weight: .semibold))
            ForEach(design.swatches) { swatch in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(.sRGB, red: Double(swatch.color.red) / 255, green: Double(swatch.color.green) / 255, blue: Double(swatch.color.blue) / 255))
                        .frame(width: 18, height: 18)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary.opacity(0.5)))
                    Button(swatch.color.hex) { design.copy(swatch.color.hex) }
                        .buttonStyle(.plain).font(.system(size: 11, design: .monospaced)).help("Copy \(swatch.color.hex)")
                    Text(swatch.color.hsl).font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(swatch.x), \(swatch.y)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                    Button { design.remove(swatch) } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            if design.swatches.count >= 2 {
                let first = design.swatches[design.swatches.count - 2].color, second = design.swatches[design.swatches.count - 1].color
                let ratio = DesignColor.contrast(first, second)
                Text("Contrast of the last two: \(String(format: "%.2f", ratio)) : 1 · \(DesignColor.grade(forContrast: ratio).rawValue)")
                    .font(.system(size: 11))
                    .foregroundStyle(DesignColor.grade(forContrast: ratio) == .fail ? Color.red : Color.secondary)
            }
        }
    }
}
