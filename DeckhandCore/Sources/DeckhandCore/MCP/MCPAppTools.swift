import Foundation

extension DeckhandMCP {
    func appTools() -> [MCPTool] {
        let app = Schema.string("The app: bundle id on iOS (com.example.app), package name on Android.")
        return [
            MCPTool(name: "list_apps",
                    description: "Lists the apps installed on a device, by bundle id (iOS) or package name (Android). Without "
                        + "include_system only the apps a person installed are listed.",
                    properties: ["device": Schema.device,
                                 "include_system": Schema.boolean("Also list the apps that come with the system. Default false."),
                                 "query": Schema.string("Only ids or names that contain this.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                var apps = try await installedApps(on: device, includeSystem: try arguments.bool("include_system", default: false))
                if let query = try arguments.optionalString("query"), !query.isEmpty {
                    apps = apps.filter { $0.id.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
                }
                let lines = apps.map { $0.name == $0.id ? $0.id : "\($0.id)  \($0.name)" }
                return .text(Self.clipped("\(apps.count) apps\n" + lines.joined(separator: "\n")))
            },
            MCPTool(name: "launch_app", description: "Starts an app, or brings it to the front.",
                    properties: ["device": Schema.device, "app": app], required: ["app"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                return try await perform(.launch(app: name), on: device, ok: "Launched \(name).")
            },
            MCPTool(name: "stop_app", description: "Quits an app (force-stop on Android).",
                    properties: ["device": Schema.device, "app": app], required: ["app"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                return try await perform(.stopApp(app: name), on: device, ok: "Stopped \(name).")
            },
            MCPTool(name: "relaunch_app",
                    description: "Quits an app and starts it again. iOS simulators only (an Android app can use stop_app and launch_app).",
                    properties: ["device": Schema.device, "app": app], required: ["app"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                return try await perform(.relaunch(app: name), on: device, ok: "Relaunched \(name).")
            },
            MCPTool(name: "install_app",
                    description: "Installs an app from a file on this Mac or an http(s) URL. iOS simulator: .app, .tar.gz or .zip; "
                        + "iPhone or iPad: .ipa or .app; Android: .apk, .apkm, .xapk, .apks (and .aab with bundletool). "
                        + "apk_library_install installs a build the library keeps.",
                    properties: ["device": Schema.device,
                                 "source": Schema.string("An absolute path on this Mac, or an http(s) URL.")],
                    required: ["source"]) { arguments in
                let device = try await device(arguments)
                let source = try arguments.string("source")
                let tool = DeviceTool.install(source)
                guard tool.fits(device) else {
                    throw MCPToolError("“\((source as NSString).lastPathComponent)” is not a build \(device.name) takes.")
                }
                return try await perform(tool, on: device, ok: "Installed.")
            },
            MCPTool(name: "uninstall_app", description: "Removes an app and its data from the device.",
                    properties: ["device": Schema.device, "app": app], required: ["app"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                return try await perform(.uninstall(app: name), on: device, ok: "Uninstalled \(name).")
            },
            MCPTool(name: "clear_app_data",
                    description: "Deletes an app's data and settings and leaves it installed, as on first launch. On a simulator the keychain and the app group stay.",
                    properties: ["device": Schema.device, "app": app], required: ["app"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                return try await perform(.clearData(app: name), on: device, ok: "Cleared the data of \(name).")
            },
            MCPTool(name: "open_url",
                    description: "Opens a URL on the device: a web page, or a deep link or universal link into an app.",
                    properties: ["device": Schema.device, "url": Schema.string("The URL, with its scheme.")],
                    required: ["url"]) { arguments in
                let device = try await device(arguments)
                let url = try arguments.string("url")
                return try await perform(.openURL(url), on: device, ok: "Opened \(url).")
            },
            MCPTool(name: "share_to_app",
                    description: "Android only: shares text, a file or several files (images, videos, PDFs) to an app the way another "
                        + "app's Share button does (ACTION_SEND, or ACTION_SEND_MULTIPLE for several), to test how it receives it. "
                        + "Give `app` (a package name) to send it straight to that app, or leave it out to have the system's picker "
                        + "open. Exactly one of `text`, `path` and `paths`.",
                    properties: ["device": Schema.device,
                                 "text": Schema.string("The text to share."),
                                 "path": Schema.string("An absolute path of a file on this Mac to share."),
                                 "paths": ["type": "array", "items": ["type": "string"], "minItems": 2,
                                           "description": "Absolute paths of several files on this Mac to share in one go. Their names must differ."],
                                 "app": Schema.string("The package that receives it, such as com.example.app.")]) { arguments in
                let device = try await device(arguments)
                let text = try arguments.optionalString("text"), path = try arguments.optionalString("path")
                let paths = try arguments.optionalStrings("paths")
                let app = try arguments.optionalString("app")
                let content: ShareContent
                switch (text, path, paths) {
                case (let text?, nil, nil): content = .text(text)
                case (nil, let path?, nil):
                    guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
                    content = .file(path)
                case (nil, nil, let paths?) where !paths.isEmpty:
                    if let missing = paths.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
                        throw MCPToolError("There is no file at \(missing).")
                    }
                    content = .files(paths)
                default: throw MCPToolError("Give one of `text`, `path` and `paths`.")
                }
                return try await perform(.share(content, app: app), on: device, ok: "Shared \(content.kind)\(app.map { " to \($0)" } ?? "").")
            },
            MCPTool(name: "send_file",
                    description: "Copies a file or folder from this Mac to the device. Android: the Download folder. Simulator: photos "
                        + "and videos go to the Photos library, anything else to Files › On My iPhone. Builds are installed instead "
                        + "(see install_app).",
                    properties: ["device": Schema.device, "path": Schema.string("An absolute path on this Mac.")],
                    required: ["path"]) { arguments in
                let device = try await device(arguments)
                let path = try arguments.string("path")
                guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
                await tools.drop([path], on: device)
                if let message = await tools.message(for: device) {
                    if message.isError { throw MCPToolError(message.text) }
                    return .text(message.text)
                }
                return .text("Sent \((path as NSString).lastPathComponent).")
            }
        ]
    }

    /// The same lists the app's own tools read, without touching what its window shows.
    private func installedApps(on device: Device, includeSystem: Bool) async throws -> [InstalledApp] {
        try await appData.installedApps(on: device, includeSystem: includeSystem)
    }
}
