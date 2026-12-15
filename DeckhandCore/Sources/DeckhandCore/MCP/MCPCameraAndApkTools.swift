import Foundation

extension DeckhandMCP {
    func cameraTools() -> [MCPTool] {
        [
            MCPTool(name: "camera_start",
                    description: "Gives an iOS simulator a camera: a picture, a looping video or this Mac's webcam. A simulator has none, so "
                        + "scanners and photo screens see nothing without this. Needs Baguette (brew install baguette). Apps that "
                        + "were already running do not see it: relaunch_app the app that uses the camera. One camera runs at a time.",
                    properties: ["device": Schema.device,
                                 "source": Schema.string("What the camera shows.", options: ["image", "video", "webcam"]),
                                 "path": Schema.string("For image and video: an absolute path on this Mac."),
                                 "webcam": Schema.string("For webcam: the camera's name. Default: the Mac's default camera.")],
                    required: ["source"]) { arguments in
                let device = try await device(arguments)
                let source: CameraSource
                switch try arguments.string("source") {
                case "image", "video":
                    let path = try arguments.string("path")
                    guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
                    source = try arguments.string("source") == "image" ? .image(path: path) : .video(path: path)
                case "webcam":
                    source = .webcam(deviceUID: try await webcamID(named: try arguments.optionalString("webcam")))
                case let other: throw MCPToolError("Unknown source “\(other)”. Use image, video or webcam.")
                }
                await camera.start(on: device, source: source, offerRelaunch: false)
                if let error = await camera.error { throw MCPToolError(error) }
                guard await camera.isActive(on: device) else { throw MCPToolError("The camera did not start.") }
                return .text("\(device.name) has a camera now. Relaunch the app that uses it (relaunch_app) so it picks it up.")
            },
            MCPTool(name: "camera_stop", description: "Takes the simulator camera away again.") { _ in
                await camera.stop()
                if let error = await camera.error { throw MCPToolError(error) }
                return .text("Camera stopped.")
            },
            MCPTool(name: "set_emulator_camera",
                    description: "Android emulator: chooses what its front or back camera shows: its software camera, a camera of this Mac, "
                        + "the virtual scene (a room with posters, see set_virtual_scene_image), a picture, a looping video or a panorama "
                        + "from a file of this Mac. The emulator reads it when it starts, so the choice applies at its next start; with "
                        + "restart the emulator starts again at once from scratch (a cold boot) and the call waits until it has booted. "
                        + "Camera apps that are already running need to be started again.",
                    properties: ["device": Schema.string("The emulator."),
                                 "camera": Schema.string("Which camera. Default back.", options: ["back", "front", "both"]),
                                 "source": Schema.string("What it shows. default leaves what the device is set up with.",
                                                         options: ["default", "emulated", "webcam", "virtual_scene", "image", "video", "panorama"]),
                                 "path": Schema.string("For image, video and panorama: an absolute path on this Mac."),
                                 "webcam": Schema.string("For webcam: the camera's name or label (webcam0). Default: the first."),
                                 "restart": Schema.boolean("Start the emulator again now. Default false.")],
                    required: ["source"]) { arguments in
                let device = try await device(arguments, running: false)
                guard device.platform == .android, !device.isPhysical else { throw MCPToolError("This is for Android emulators.") }
                let source = try await androidCameraSource(arguments)
                var setup = cameraStore.setup(for: device.name)
                switch try arguments.optionalString("camera") ?? "back" {
                case "front": setup.front = source
                case "both": setup.front = source; setup.back = source
                default: setup.back = source
                }
                cameraStore.save(setup, for: device.name)
                guard try arguments.bool("restart", default: false) else {
                    return .text("Saved. \(device.name) shows it from its next start" + (device.state == .running ? " (restart: true starts it again now)." : "."))
                }
                if device.state == .running { try await run(.coldBoot, on: device) } else { try await run(.start, on: device) }
                return try await waitUntilBooted(device, timeout: .seconds(180))
            },
            MCPTool(name: "set_virtual_scene_image",
                    description: "Android emulator whose camera is the virtual scene: hangs a picture on the wall or the table of the room the "
                        + "camera looks at, at once. Without a path the default picture comes back.",
                    properties: ["device": Schema.device,
                                 "surface": Schema.string("Where the picture goes.", options: ["wall", "table"]),
                                 "path": Schema.string("An absolute path of an image on this Mac.")],
                    required: ["surface"]) { arguments in
                let device = try await device(arguments)
                guard device.platform == .android, !device.isPhysical, let sdk = locateSDK() else { throw MCPToolError("This is for Android emulators.") }
                guard let surface = VirtualSceneSurface(rawValue: try arguments.string("surface")) else { throw MCPToolError("surface is wall or table.") }
                let path = try arguments.optionalString("path")
                if let path, !FileManager.default.fileExists(atPath: path) { throw MCPToolError("There is no file at \(path).") }
                do {
                    try await EmulatorTools(runner: runner, sdk: sdk).setVirtualSceneImage(device, surface: surface, path: path)
                } catch {
                    throw MCPToolError(ErrorMessage.friendly(error) + " The camera has to be the virtual scene (set_emulator_camera).")
                }
                return .text(path.map { "Hung \(($0 as NSString).lastPathComponent) on the \(surface.rawValue)." } ?? "The \(surface.rawValue) has its own picture again.")
            }
        ]
    }

    @MainActor
    private func androidCameraSource(_ arguments: MCPArguments) async throws -> AndroidCameraSource {
        let name = try arguments.string("source")
        switch name {
        case "default": return .asConfigured
        case "emulated": return AndroidCameraSource(.emulated)
        case "virtual_scene": return AndroidCameraSource(.virtualScene)
        case "webcam":
            guard let sdk = locateSDK() else { throw MCPToolError("Android SDK not found — set path in Settings") }
            let webcams = await EmulatorService(runner: runner, sdk: sdk).webcams()
            guard !webcams.isEmpty else { throw MCPToolError("This Mac has no camera the emulator can use.") }
            guard let wanted = try arguments.optionalString("webcam") else { return AndroidCameraSource(.webcam, value: webcams[0].label) }
            guard let found = webcams.first(where: { $0.label == wanted || $0.name.localizedCaseInsensitiveContains(wanted) }) else {
                throw MCPToolError("No camera is called “\(wanted)”. There are: " + webcams.map { "\($0.name) (\($0.label))" }.joined(separator: ", "))
            }
            return AndroidCameraSource(.webcam, value: found.label)
        case "image", "video", "panorama":
            let path = try arguments.string("path")
            guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
            return AndroidCameraSource(name == "image" ? .image : name == "video" ? .video : .panorama, value: path)
        default: throw MCPToolError("Unknown source “\(name)”.")
        }
    }

    @MainActor
    private func webcamID(named name: String?) async throws -> String {
        camera.loadWebcams()
        let webcams = camera.webcams
        guard !webcams.isEmpty else { throw MCPToolError("This Mac has no camera Deckhand can use.") }
        if let name {
            guard let found = webcams.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) else {
                throw MCPToolError("No camera is called “\(name)”. There are: " + webcams.map(\.name).joined(separator: ", "))
            }
            return found.id
        }
        return (webcams.first(where: \.isDefault) ?? webcams[0]).id
    }

    func apkTools() -> [MCPTool] {
        [
            MCPTool(name: "apk_library_list",
                    description: "Lists the Android builds Deckhand keeps for installing again and again, with their package and version. "
                        + "With an Android device, each says whether that device has it (installed, another version, or not).",
                    properties: ["device": Schema.string("An Android device, to say what it has installed.")], readOnly: true) { arguments in
                await apkLibrary.reload()
                var statusFor: (ApkLibraryEntry) async -> String? = { _ in nil }
                if try arguments.optionalString("device") != nil {
                    let device = try await device(arguments)
                    guard device.platform == .android else { throw MCPToolError("The library is for Android devices.") }
                    await apkLibrary.loadInstalled(for: device)
                    statusFor = { entry in
                        switch await apkLibrary.status(of: entry) {
                        case .unknown: nil
                        case .notInstalled: "not installed"
                        case .installed: "installed"
                        case .differentVersion(let code): "installed: build \(code)"
                        }
                    }
                }
                let entries = await apkLibrary.entries
                guard !entries.isEmpty else { return .text("The library is empty. apk_library_add puts a build in.") }
                var lines: [String] = []
                for entry in entries {
                    var line = "\(entry.id)  \(entry.label)  \(entry.packageName ?? "?")  \(entry.versionDescription ?? "")  \(entry.fileName)"
                    if let status = await statusFor(entry) { line += "  [\(status)]" }
                    lines.append(line)
                }
                return .text(Self.clipped(lines.joined(separator: "\n")))
            },
            MCPTool(name: "apk_library_add",
                    description: "Copies a build (.apk, .apks, .apkm or .xapk) into the library, reading its name, package and version.",
                    properties: ["path": Schema.string("An absolute path on this Mac.")], required: ["path"]) { arguments in
                let path = try arguments.string("path")
                guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
                await apkLibrary.add(paths: [path])
                guard let message = await apkLibrary.message else { return .text("Added.") }
                if message.isError { throw MCPToolError(message.text) }
                return .text(message.text)
            },
            MCPTool(name: "apk_library_install",
                    description: "Installs a build from the library on an Android device: it replaces the app that is there when the "
                        + "version is newer (or the same, or older where Android allows it).",
                    properties: ["device": Schema.device,
                                 "build": Schema.string("The library entry: its id, its package name, or its name (a part is enough).")],
                    required: ["build"]) { arguments in
                let device = try await device(arguments)
                guard device.platform == .android else { throw MCPToolError("The library is for Android devices.") }
                await apkLibrary.reload()
                let entry = try await libraryEntry(try arguments.string("build"))
                let path = await apkLibrary.filePath(of: entry)
                return try await perform(.install(path), on: device, ok: "Installed \(entry.label).")
            },
            MCPTool(name: "apk_library_remove", description: "Takes a build out of the library, and deletes its copy.",
                    properties: ["build": Schema.string("The library entry: its id, its package name, or its name.")],
                    required: ["build"], destructive: true) { arguments in
                await apkLibrary.reload()
                let entry = try await libraryEntry(try arguments.string("build"))
                await apkLibrary.remove(entry)
                return .text("Removed \(entry.label) from the library.")
            }
        ]
    }

    @MainActor
    private func libraryEntry(_ reference: String) throws -> ApkLibraryEntry {
        let entries = apkLibrary.entries
        if let exact = entries.first(where: { $0.id == reference || $0.packageName == reference }) { return exact }
        let named = entries.filter { $0.label.localizedCaseInsensitiveContains(reference) || $0.fileName.localizedCaseInsensitiveContains(reference) }
        if named.count == 1 { return named[0] }
        throw MCPToolError(named.isEmpty
            ? "Nothing in the library matches “\(reference)”. apk_library_list shows what is there."
            : "“\(reference)” matches several builds: " + named.map { "\($0.label) \($0.versionDescription ?? "") (\($0.id))" }.joined(separator: ", "))
    }
}
