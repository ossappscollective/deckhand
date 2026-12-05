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
            }
        ]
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
