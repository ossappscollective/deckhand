import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ScreenSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// One picture of a device's screen, and its size in pixels: the space touches and `ScreenElement`s are given in.
public struct ScreenshotImage: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let size: ScreenSize
}

/// A part of what the screen shows, in screen pixels.
public struct ScreenElement: Equatable, Sendable {
    public var role: String
    public var label: String?
    public var value: String?
    public var identifier: String?
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var enabled = true
    /// Something a finger does something to: a button, a field, a switch, a row that takes a tap.
    public var interactive = false
    /// It scrolls and does nothing else when touched: what a finger lands on in a list, not what it presses.
    public var scrolls = false
    /// What it is drawn over: the layer of its window and the drawing order of it and of each view it is in, from the outside in.
    /// Of two elements that overlap, the one with the greater path is on top (one that has the other's path in front of its own is a
    /// view inside it). Empty where the device does not say.
    public var z: [Int] = []
    public var traits: [String] = []

    public var centerX: Int { x + width / 2 }
    public var centerY: Int { y + height / 2 }
}

public struct ScreenTree: Equatable, Sendable {
    public var size: ScreenSize
    /// The app in the foreground, when the device says which.
    public var app: String?
    public var elements: [ScreenElement]
    /// Views that have an identifier and nothing else to show for it: not listed as elements, but they say what a button of their
    /// size is called (React Native puts a test id on a view inside the one that is pressed).
    public var markers: [ScreenElement] = []
    /// How the screen is turned, in quarter turns (0 upright), where the device says.
    public var rotation = 0
    /// Pixels in a point, where the device says (an iOS simulator does): 1 when it does not.
    public var scale = 1.0
}

/// Remembers how big each device's screen was last seen, so a touch can be given in pixels without looking again.
public final class ScreenGeometry: @unchecked Sendable {
    private let lock = NSLock()
    private var sizes: [String: ScreenSize] = [:]

    private var physical: [String: ScreenSize] = [:]

    public init() {}

    /// What the device says its display is, upright (`wm size`): the screen of a device does not change with what is on it.
    func physicalSize(of device: Device) -> ScreenSize? { lock.withLock { physical[device.id] } }
    func rememberPhysical(_ size: ScreenSize, of device: Device) { lock.withLock { physical[device.id] = size } }

    public func size(of device: Device) -> ScreenSize? { lock.withLock { sizes[device.id] } }

    public func remember(_ size: ScreenSize, of device: Device) { lock.withLock { sizes[device.id] = size } }

    public func forget(_ device: Device) { lock.withLock { sizes[device.id] = nil } }
}

/// Looks at a device's screen: a picture, and the elements it is made of.
public struct DeviceScreen: Sendable {
    private let runner: any ShellRunner
    private let streamer: any ByteStreaming
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let locateBaguette: @Sendable () -> String?
    private let temporaryDirectory: String
    public let geometry: ScreenGeometry
    /// A reader that stays connected to an Android device while it is wanted: reads that take milliseconds, not two seconds.
    private let reader: AndroidHierarchy?

    public init(runner: any ShellRunner = ProcessShellRunner(), streamer: any ByteStreaming = ProcessByteStreamer(),
                geometry: ScreenGeometry = ScreenGeometry(), temporaryDirectory: String = NSTemporaryDirectory(),
                locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() },
                reader: AndroidHierarchy? = nil, locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.streamer = streamer
        self.reader = reader
        self.geometry = geometry
        self.temporaryDirectory = temporaryDirectory
        self.locateBaguette = locateBaguette
        self.locateSDK = locateSDK
    }

    // MARK: Picture

    public func screenshot(_ device: Device) async throws -> ScreenshotImage {
        let image = try Self.compress(try await rawScreenshot(device))
        geometry.remember(image.size, of: device)
        return image
    }

    private func rawScreenshot(_ device: Device) async throws -> Data {
        switch (device.platform, device.isPhysical) {
        case (.android, _): try await androidScreenshot(device)
        case (.ios, false): try await SimulatorTools(runner: runner).captureFrame(device)
        case (.ios, true): try await physicalIOSScreenshot(device)
        }
    }

    /// The screen as the device made the picture, with none of the loss of the JPEG a model is sent: what a colour is read off.
    public func pixels(_ device: Device) async throws -> PixelImage {
        let raw = try await rawScreenshot(device)
        guard let image = PixelImage(data: raw) else {
            throw ShellError(command: "screenshot", exitCode: 1, stderr: "The picture of the screen could not be read")
        }
        geometry.remember(ScreenSize(width: image.width, height: image.height), of: device)
        return image
    }

    /// The bars, cutouts and keyboard that the system keeps on the screen, as the device is turned now: read from an Android device
    /// (`dumpsys window`), and from the known sizes of the iPhone model for an iOS simulator, which does not say. Nil for a device
    /// that tells nothing and is not known.
    public func insets(_ device: Device, landscape: Bool) async throws -> DeviceInsets? {
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            guard let sdk = locateSDK() else {
                throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings")
            }
            guard let serial = device.serial else {
                throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
            }
            let dump = try await runner.run(sdk.adbPath, ["-s", serial, "shell",
                                                         "dumpsys window displays | grep -E 'InsetsSource id|mDisplayCutout='"])
            // the frames are of the screen as it is turned; `wm size` is upright
            let upright = try await metrics(device).size
            let turned = (upright.width > upright.height) == landscape ? upright : ScreenSize(width: upright.height, height: upright.width)
            return AndroidInsets.parse(dump, width: turned.width, height: turned.height)
        case (.ios, false):
            let metrics = try await metrics(device)
            return IOSInsets.insets(pointWidth: Double(metrics.size.width) / metrics.scale, pointHeight: Double(metrics.size.height) / metrics.scale,
                                    scale: metrics.scale, landscape: landscape)
        case (.ios, true):
            return nil
        }
    }

    /// The size of the screen in pixels and what a point or a dp is: `wm size` and `wm density` of an Android device, what the
    /// accessibility tree of an iOS simulator says. A device that does not say has a scale of 1, and its sizes are in pixels.
    public func metrics(_ device: Device) async throws -> DisplayMetrics {
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            guard let sdk = locateSDK() else {
                throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings")
            }
            guard let serial = device.serial else {
                throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
            }
            async let size = runner.run(sdk.adbPath, ["-s", serial, "shell", "wm", "size"])
            async let density = runner.run(sdk.adbPath, ["-s", serial, "shell", "wm", "density"])
            let (sizeText, densityText) = (try await size, try await density)
            let pixels: ScreenSize
            if let reported = Self.parseWMSize(sizeText) { pixels = reported } else { pixels = try await self.size(of: device) }
            let dpi = DisplayMetrics.parseDensity(densityText)
            return DisplayMetrics(size: pixels, scale: dpi.map { Double($0) / 160 } ?? 1, unit: "dp")
        case (.ios, false):
            let tree = try await simulatorTree(device)
            return DisplayMetrics(size: tree.size, scale: tree.scale, unit: "pt")
        case (.ios, true):
            return DisplayMetrics(size: try await size(of: device), scale: 1, unit: "px")
        }
    }

    private func androidScreenshot(_ device: Device) async throws -> Data {
        guard let sdk = locateSDK() else {
            throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings")
        }
        guard let serial = device.serial else {
            throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
        }
        // `exec-out` hands the PNG over untouched, with no file on the device
        let stream = streamer.stream(sdk.adbPath, ["-s", serial, "exec-out", "screencap", "-p"])
        return try await withDeadline(.seconds(20), "adb screencap") {
            var data = Data()
            for try await chunk in stream { data.append(chunk) }
            return data
        }
    }

    private func physicalIOSScreenshot(_ device: Device) async throws -> Data {
        let directory = temporaryDirectory + "/deckhand-mcp"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = try await PhysicalIOSTools(runner: runner).screenshot(device, directory: directory)
        defer { try? FileManager.default.removeItem(atPath: path) }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    /// A picture for a model: JPEG at the screen's own size, so what it sees is what a touch is given in. PNGs of a phone
    /// screen are several megabytes.
    static func compress(_ data: Data) throws -> ScreenshotImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ShellError(command: "screenshot", exitCode: 1, stderr: "The device did not give a picture")
        }
        let size = ScreenSize(width: image.width, height: image.height)
        if CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString {
            return ScreenshotImage(data: data, mimeType: "image/jpeg", size: size)
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ShellError(command: "screenshot", exitCode: 1, stderr: "Could not encode the picture")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ShellError(command: "screenshot", exitCode: 1, stderr: "Could not encode the picture")
        }
        return ScreenshotImage(data: output as Data, mimeType: "image/jpeg", size: size)
    }

    /// The size of the screen, from the last picture or tree, or from a new picture.
    public func size(of device: Device) async throws -> ScreenSize {
        if let known = geometry.size(of: device) { return known }
        return try await screenshot(device).size
    }

    // MARK: Elements

    /// The screen as the connected reader of an Android device sees it, and nothing when there is none or it had nothing to read: a
    /// read that would take two seconds is not what a caller that wants the screen at this moment can use.
    public func fastTree(_ device: Device) async -> ScreenTree? {
        guard let reader, reader.isRunning(device), let xml = try? await reader.dump(device),
              let tree = UIAutomatorParser.parse(xml) else { return nil }
        geometry.remember(tree.size, of: device)
        return tree
    }

    public func tree(_ device: Device) async throws -> ScreenTree {
        let tree: ScreenTree
        switch (device.platform, device.isPhysical) {
        case (.android, _): tree = try await androidTree(device)
        case (.ios, false): tree = try await simulatorTree(device)
        case (.ios, true):
            // the phone gives its tree in points only: the scale is that of its screenshot, which every touch is given in
            tree = try await simulatorTree(device, pixels: try await size(of: device))
        }
        geometry.remember(tree.size, of: device)
        return tree
    }

    private func androidTree(_ device: Device) async throws -> ScreenTree {
        guard let sdk = locateSDK() else {
            throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings")
        }
        guard let serial = device.serial else {
            throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
        }
        // a reader that is connected answers at once; one that does not leaves it to `uiautomator dump`
        if let reader, reader.isRunning(device), let xml = try? await reader.dump(device), let tree = UIAutomatorParser.parse(xml) {
            return tree
        }
        var lastFailure = "the screen could not be read"
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(600)) }
            let output = try await withDeadline(.seconds(25), "uiautomator dump") {
                try await runner.run(sdk.adbPath, ["-s", serial, "shell", Self.androidDumpCommand])
            }
            if var tree = UIAutomatorParser.parse(output) {
                // with a popup open the dump may be the popup's alone, whose size is not the screen's
                if let display = await displaySize(of: device, serial: serial, sdk: sdk, rotation: tree.rotation) { tree.size = display }
                return tree
            }
            // only one program can use UI automation at a time: a test run or Appium holding it makes the dump fail
            // (the failure itself goes to logcat; what the shell prints is the word "Killed")
            if output.contains("already registered") || output.trimmingCharacters(in: .whitespacesAndNewlines) == "Killed" {
                throw ShellError(command: "uiautomator dump", exitCode: 1, stderr: "UI automation did not start on \(device.name). "
                    + "Another program probably holds it (a UI test run, Appium, Maestro): stop it, then ask again. "
                    + "Screenshots still work.")
            }
            // a screen that is changing gives "null root node"; a moment later it answers
            lastFailure = output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200).description
        }
        throw ShellError(command: "uiautomator dump", exitCode: 1, stderr: lastFailure)
    }

    /// The display of an Android device as it is turned (`wm size` says it upright, once for each device).
    private func displaySize(of device: Device, serial: String, sdk: AndroidSDK, rotation: Int) async -> ScreenSize? {
        var upright = geometry.physicalSize(of: device)
        if upright == nil {
            let output = (try? await runner.run(sdk.adbPath, ["-s", serial, "shell", "wm", "size"])) ?? ""
            upright = Self.parseWMSize(output)
            if let upright { geometry.rememberPhysical(upright, of: device) }
        }
        guard let upright else { return nil }
        return rotation % 2 == 1 ? ScreenSize(width: upright.height, height: upright.width) : upright
    }

    /// `Physical size: 1080x2400`, and `Override size: …` after it when the user has set one: that is the one in use.
    static func parseWMSize(_ output: String) -> ScreenSize? {
        var found: ScreenSize?
        for line in output.split(separator: "\n") {
            guard let match = line.firstMatch(of: /(Physical|Override) size:\s*(\d+)x(\d+)/),
                  let width = Int(match.2), let height = Int(match.3) else { continue }
            if found == nil || match.1 == "Override" { found = ScreenSize(width: width, height: height) }
        }
        return found
    }

    /// The dump goes to a file and is read back: `/dev/stdout` gives no XML on some versions, and `exec-out` with
    /// `/dev/tty` not on all of them. What the tool says about a failure comes first, then the XML.
    static let androidDumpCommand = "uiautomator dump /data/local/tmp/deckhand-ui-$$.xml 2>&1; "
        + "cat /data/local/tmp/deckhand-ui-$$.xml 2>/dev/null; rm -f /data/local/tmp/deckhand-ui-$$.xml"

    /// The views of the app in front, with their classes where the device tells (an Android app; a simulator gives the
    /// accessibility tree, which has roles and labels instead).
    public func viewTree(_ device: Device) async throws -> ViewTree {
        let tree: ViewTree
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            guard let sdk = locateSDK() else {
                throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings")
            }
            guard let serial = device.serial else {
                throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
            }
            // `dumpsys activity top` lists some tasks and not always the one on the screen: ask which app is in front, then
            // for the views of that app only, so that what is shown is never another app's
            let front = try await withDeadline(.seconds(15), "dumpsys activity") {
                try await runner.run(sdk.adbPath, ["-s", serial, "shell",
                                                   "dumpsys activity activities | grep -m3 -E 'topResumedActivity|ResumedActivity'"])
            }
            guard let package = LogAppDiscovery.parseForegroundPackage(front) else {
                throw ShellError(command: "dumpsys activity", exitCode: 1,
                                 stderr: "No app is showing a window on \(device.name), or it is on the home screen.")
            }
            let dump = try await withDeadline(.seconds(15), "dumpsys activity") {
                try await runner.run(sdk.adbPath, ["-s", serial, "shell", "dumpsys", "activity", package])
            }
            guard var parsed = AndroidViewDumpParser.parse(dump) else {
                throw ShellError(command: "dumpsys activity", exitCode: 1,
                                 stderr: "\(package) gave no views: it may be busy, or draw without views.")
            }
            parsed.app = package
            // `Physical density: 420` and, when it was changed, `Override density: 480`: a dp is density / 160 pixels
            if let density = try? await runner.run(sdk.adbPath, ["-s", serial, "shell", "wm", "density"]) {
                parsed.scale = Self.density(in: density).map { $0 / 160 }
            }
            tree = parsed
        case (.ios, false):
            guard let baguette = locateBaguette() else { throw MissingToolError(.baguette, for: "Reading a simulator's views") }
            let json = try await withDeadline(.seconds(20), "baguette describe-ui") {
                try await runner.run(baguette, ["describe-ui", "--udid", device.id])
            }
            guard let parsed = BaguetteTreeParser.parseTree(json) else {
                throw ShellError(command: "baguette describe-ui", exitCode: 1, stderr: "Baguette did not describe the screen")
            }
            tree = parsed
        case (.ios, true):
            throw ShellError(command: "ui", exitCode: 1, stderr: "Apple offers no way to read the views of a real iPhone or iPad.")
        }
        return tree
    }

    static func density(in output: String) -> Double? {
        let override = output.firstMatch(of: /Override density: (\d+)/).flatMap { Double($0.1) }
        let physical = output.firstMatch(of: /Physical density: (\d+)/).flatMap { Double($0.1) }
        return override ?? physical
    }

    private static let readings = ReadingGate()

    private func simulatorTree(_ device: Device, pixels: ScreenSize? = nil) async throws -> ScreenTree {
        guard let baguette = locateBaguette() else { throw MissingToolError(.baguette, for: "Reading the screen of a simulator or an iPhone") }
        // one read of a device at a time: a phone answers two at once with neither, and the deadline of the one that waits starts late
        let json = try await Self.readings.one(at: device.id) {
            try await withDeadline(.seconds(20), "baguette describe-ui") {
                try await runner.run(baguette, ["describe-ui", "--udid", device.id])
            }
        }
        guard let tree = BaguetteTreeParser.parse(json, fallbackPixels: pixels) else {
            throw ShellError(command: "baguette describe-ui", exitCode: 1,
                             stderr: "Baguette did not describe the screen: \(json.prefix(200))")
        }
        return tree
    }
}

/// Lets one reading of a device's screen run at a time, in the order they were asked for.
actor ReadingGate {
    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func one<T: Sendable>(at id: String, _ work: @Sendable () async throws -> T) async throws -> T {
        if busy.contains(id) {
            await withCheckedContinuation { waiting[id, default: []].append($0) }
        } else {
            busy.insert(id)
        }
        defer { next(id) }
        return try await work()
    }

    private func next(_ id: String) {
        if var queue = waiting[id], !queue.isEmpty {
            queue.removeFirst().resume()
            waiting[id] = queue
        } else {
            busy.remove(id)
            waiting[id] = nil
        }
    }
}

/// `baguette describe-ui`: the accessibility tree of the app in front, with frames in points.
enum BaguetteTreeParser {
    static let interactiveRoles: Set<String> = [
        "Button", "TextField", "SecureTextField", "TextArea", "SearchField", "Switch", "Slider", "Link", "CheckBox",
        "RadioButton", "PopUpButton", "MenuItem", "MenuButton", "Cell", "Tab", "Stepper", "Picker", "SegmentedControl"
    ]

    /// `fallbackPixels` is the size of the screen in pixels for a device whose tree does not say (an iPhone's gives points only).
    static func parse(_ json: String, fallbackPixels: ScreenSize? = nil) -> ScreenTree? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)), root.object != nil else { return nil }
        let screen = root["screen"]
        guard let pointWidth = screen?["width"]?.double, let pointHeight = screen?["height"]?.double, pointWidth > 0 else { return nil }
        let pixels = screen?["target"]?["pixelSize"]
        let scale = (pixels?["width"]?.double).map { $0 / pointWidth } ?? fallbackPixels.map { Double($0.width) / pointWidth } ?? 1
        let size = ScreenSize(width: Int(pixels: pointWidth * scale),
                              height: Int(pixels: pixels?["height"]?.double ?? pointHeight * scale))
        var elements: [ScreenElement] = []
        func walk(_ node: JSONValue) {
            if let element = element(of: node, scale: scale) { elements.append(element) }
            for child in node["children"]?.array ?? [] { walk(child) }
        }
        for child in root["children"]?.array ?? [] { walk(child) }
        return ScreenTree(size: size, app: root["label"]?.string.flatMap { $0.isEmpty ? nil : $0 }, elements: elements, scale: scale)
    }

    private static func element(of node: JSONValue, scale: Double) -> ScreenElement? {
        guard node["hidden"]?.bool != true, let frame = node["frame"],
              let x = frame["x"]?.double, let y = frame["y"]?.double,
              let width = frame["width"]?.double, let height = frame["height"]?.double,
              width > 0, height > 0 else { return nil }
        func text(_ key: String) -> String? {
            guard let value = node[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        let role = (node["role"]?.string ?? "Element").replacing(/^AX/, with: "")
        let label = text("label") ?? text("title")
        let value = text("value")
        let identifier = text("identifier")
        let interactive = interactiveRoles.contains(role)
        guard label != nil || value != nil || identifier != nil || interactive else { return nil }
        var traits: [String] = []
        if node["focused"]?.bool == true { traits.append("focused") }
        return ScreenElement(role: role, label: label, value: value, identifier: identifier,
                             x: Int(pixels: x * scale), y: Int(pixels: y * scale),
                             width: Int(pixels: width * scale), height: Int(pixels: height * scale),
                             enabled: node["enabled"]?.bool ?? true, interactive: interactive, traits: traits)
    }
}

/// `uiautomator dump`: the view hierarchy of the app in front, with bounds in pixels.
final class UIAutomatorParser: NSObject, XMLParserDelegate {
    private var elements: [ScreenElement] = []
    private var markers: [ScreenElement] = []
    /// The window layer and drawing order of the nodes the parser is in.
    private var orders: [Int] = []
    private var size: ScreenSize?
    /// The screen is as big as the biggest window: a popup or a dialog is a window of its own, and the first one listed may be it.
    /// A reader says the size itself.
    private var isSizeFixed = false
    private var rotation = 0
    private var depth = 0
    private var app: String?

    static func parse(_ output: String) -> ScreenTree? {
        // the tool prints a line after the XML ("UI hierchary dumped to: ..."), and an error instead of it when it fails
        guard let start = output.range(of: "<?xml") ?? output.range(of: "<hierarchy"),
              let end = output.range(of: "</hierarchy>") else { return nil }
        let parser = XMLParser(data: Data(output[start.lowerBound..<end.upperBound].utf8))
        let delegate = UIAutomatorParser()
        parser.delegate = delegate
        guard parser.parse(), let size = delegate.size else { return nil }
        return ScreenTree(size: size, app: delegate.app, elements: delegate.elements, markers: delegate.markers,
                          rotation: delegate.rotation)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        if elementName == "hierarchy" {
            rotation = Int(attributes["rotation"] ?? "") ?? 0
            // the reader says how big the screen is: the window at the bottom is not always all of it
            if let width = Int(attributes["width"] ?? ""), let height = Int(attributes["height"] ?? ""), width > 0, height > 0 {
                size = ScreenSize(width: width, height: height)
                isSizeFixed = true
            }
            return
        }
        if elementName == "window" {
            orders.append(Int(attributes["layer"] ?? "") ?? 0)
            return
        }
        guard elementName == "node" else { return }
        orders.append(Int(attributes["drawing-order"] ?? "") ?? 0)
        depth += 1
        guard let bounds = Self.bounds(attributes["bounds"]) else { return }
        if !isSizeFixed, depth == 1 {
            let extent = ScreenSize(width: bounds.x + bounds.width, height: bounds.y + bounds.height)
            size = ScreenSize(width: max(size?.width ?? 0, extent.width), height: max(size?.height ?? 0, extent.height))
        }
        if app == nil, let package = attributes["package"], !package.isEmpty, package != "com.android.systemui" { app = package }
        func text(_ key: String) -> String? {
            guard let value = attributes[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        func flag(_ key: String) -> Bool { attributes[key] == "true" }
        let className = attributes["class"] ?? "View"
        let role = className.split(separator: ".").last.map(String.init) ?? className
        let label = text("text") ?? text("content-desc")
        let interactive = flag("clickable") || flag("long-clickable") || flag("checkable") || flag("scrollable")
            || className.hasSuffix("EditText")
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard label != nil || interactive else {
            if let identifier = text("resource-id") {
                markers.append(ScreenElement(role: role, identifier: identifier, x: bounds.x, y: bounds.y,
                                             width: bounds.width, height: bounds.height))
            }
            return
        }
        let presses = flag("clickable") || flag("long-clickable") || flag("checkable") || className.hasSuffix("EditText")
        var traits: [String] = []
        for (key, name) in [("checked", "checked"), ("selected", "selected"), ("focused", "focused"),
                            ("scrollable", "scrollable"), ("password", "password")] where flag(key) { traits.append(name) }
        elements.append(ScreenElement(role: role, label: label,
                                      value: nil, identifier: text("resource-id"),
                                      x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height,
                                      enabled: attributes["enabled"] != "false", interactive: interactive,
                                      scrolls: interactive && !presses, z: orders, traits: traits))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if (elementName == "node" || elementName == "window"), !orders.isEmpty { orders.removeLast() }
        if elementName == "node", depth > 0 { depth -= 1 }
    }

    /// `[0,63][1080,210]`
    static func bounds(_ text: String?) -> (x: Int, y: Int, width: Int, height: Int)? {
        guard let text, let match = text.firstMatch(of: /\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]/),
              let x1 = Int(match.1), let y1 = Int(match.2), let x2 = Int(match.3), let y2 = Int(match.4) else { return nil }
        return (x1, y1, x2 - x1, y2 - y1)
    }
}
