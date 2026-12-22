import Foundation

extension DeckhandMCP {
    func environmentTools() -> [MCPTool] {
        [
            MCPTool(name: "set_location",
                    description: "Sets the device's GPS position: a simulator, an emulator or a real iPhone (clear_location puts its real one back). "
                        + "Not for an Android phone.",
                    properties: ["device": Schema.device, "latitude": Schema.number("Degrees, -90 to 90."),
                                 "longitude": Schema.number("Degrees, -180 to 180.")],
                    required: ["latitude", "longitude"]) { arguments in
                let device = try await device(arguments)
                let (latitude, longitude) = (try arguments.double("latitude"), try arguments.double("longitude"))
                guard (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
                    throw MCPToolError("Latitude is -90 to 90 and longitude -180 to 180.")
                }
                return try await perform(.location(latitude: latitude, longitude: longitude), on: device,
                                         ok: "Location set to \(latitude), \(longitude).")
            },
            MCPTool(name: "clear_location", description: "Stops simulating a position. iOS simulators and iPhones.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                return try await perform(.clearLocation, on: device, ok: "Location cleared.")
            },
            MCPTool(name: "set_appearance", description: "Switches the system between dark and light mode.",
                    properties: ["device": Schema.device, "mode": Schema.string("dark or light.", options: ["dark", "light"])],
                    required: ["mode"]) { arguments in
                let device = try await device(arguments)
                let mode = try arguments.string("mode")
                guard mode == "dark" || mode == "light" else { throw MCPToolError("Mode is “dark” or “light”.") }
                return try await perform(.appearance(dark: mode == "dark"), on: device, ok: "\(mode.capitalized) mode on.")
            },
            MCPTool(name: "set_text_size", description: "Makes the system text one step larger or smaller.",
                    properties: ["device": Schema.device, "direction": Schema.string("larger or smaller.", options: ["larger", "smaller"])],
                    required: ["direction"]) { arguments in
                let device = try await device(arguments)
                let direction = try arguments.string("direction")
                guard direction == "larger" || direction == "smaller" else { throw MCPToolError("Direction is “larger” or “smaller”.") }
                return try await perform(.textSize(larger: direction == "larger"), on: device, ok: "Text \(direction).")
            },
            MCPTool(name: "set_status_bar",
                    description: "Sets a simulator's status bar to the clean 9:41 look of marketing screenshots, or back. iOS simulators only (a real iPhone cannot).",
                    properties: ["device": Schema.device, "clean": Schema.boolean("true for the clean bar, false to restore it.")],
                    required: ["clean"]) { arguments in
                let device = try await device(arguments)
                return try await perform(.statusBar(clean: try arguments.bool("clean", default: true)), on: device, ok: "Done.")
            },
            MCPTool(name: "keep_awake",
                    description: "Keeps a real iPhone from locking while you work on it: Deckhand presses Shift on it at an interval (20 seconds "
                        + "unless the person changed it in Settings), which types nothing and counts as someone being there. Call it with "
                        + "enabled true before a long task on a phone and with enabled false when done. It ends by itself after “minutes” "
                        + "(the person's setting, 30 by default; a day at the most), so a task that stops without saying so does not leave "
                        + "the phone lit. It cannot unlock a phone that has locked already, which takes its passcode: unlock it, then call "
                        + "this. The phone's Auto-Lock setting is not changed. iPhones and iPads only.",
                    properties: ["device": Schema.device,
                                 "enabled": Schema.boolean("true to keep the phone awake, false to let it lock again. Default true."),
                                 "minutes": Schema.integer("How long to hold it at the most. Default is the person's setting.")]) { arguments in
                let device = try await device(arguments)
                let enabled = try arguments.bool("enabled", default: true)
                return try await perform(.keepAwake(enabled: enabled, minutes: try arguments.optionalInt("minutes")), on: device,
                                         ok: enabled ? "Keeping the phone awake." : "The phone may lock again.")
            },
            MCPTool(name: "set_animations",
                    description: "Turns the system animations on or off, which makes UI tests faster and steadier. Android only.",
                    properties: ["device": Schema.device, "enabled": Schema.boolean("true for animations on.")],
                    required: ["enabled"]) { arguments in
                let device = try await device(arguments)
                return try await perform(.animations(enabled: try arguments.bool("enabled", default: true)), on: device, ok: "Done.")
            },
            MCPTool(name: "set_soft_keyboard",
                    description: "Makes the on-screen keyboard show when a text field has the focus, or lets the device decide again. "
                        + "An emulator or simulator hides its keyboard while it has a hardware keyboard: on Android this turns on "
                        + "show_ime_with_hard_keyboard and, when the input method is one a test tool left behind that draws no keyboard "
                        + "(agent-device, Maestro, ADB Keyboard), puts the normal one back; on an iOS simulator it disconnects the hardware "
                        + "keyboard. A field that has the focus already needs a tap (or tap it again) to bring the keyboard up. Not for a "
                        + "phone on a cable, except an Android one.",
                    properties: ["device": Schema.device, "show": Schema.boolean("true to show the keyboard, false to let the device decide.")],
                    required: ["show"]) { arguments in
                let device = try await device(arguments)
                guard DeviceTool.softKeyboard(show: true).isSupported(for: device) else {
                    throw MCPToolError("\(device.name) has no keyboard to switch from here.")
                }
                return try await perform(.softKeyboard(show: try arguments.bool("show", default: true)), on: device, ok: "Done.")
            },
            MCPTool(name: "set_accessibility",
                    description: "Switches an accessibility setting, to check an app against it: reduce_motion, reduce_transparency, "
                        + "increase_contrast, differentiate_without_color, button_shapes and invert_colors on an iOS simulator; reduce_motion "
                        + "(the animation scales), increase_contrast, invert_colors, grayscale and bold_text on an Android device. "
                        + "accessibility_settings says which a device has and which are on. An iOS app that is running reads a setting when it "
                        + "starts: relaunch_app after.",
                    properties: ["device": Schema.device,
                                 "setting": Schema.string("The setting.", options: AccessibilityOption.allCases.map(\.rawValue)),
                                 "enabled": Schema.boolean("true to switch it on.")],
                    required: ["setting", "enabled"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("setting")
                guard let option = AccessibilityOption(rawValue: name) else {
                    throw MCPToolError("Setting is one of: \(AccessibilityOption.allCases.map(\.rawValue).joined(separator: ", ")).")
                }
                guard option.isSupported(for: device) else {
                    let has = AccessibilityOption.options(for: device.platform).map(\.rawValue).joined(separator: ", ")
                    throw MCPToolError("\(option.title) is not a setting of this device.\(device.isPhysical && device.platform == .ios ? " An iPhone or iPad on a cable has none." : " It has: \(has).")")
                }
                return try await perform(.accessibility(option, enabled: try arguments.bool("enabled", default: true)), on: device, ok: "Done.")
            },
            MCPTool(name: "accessibility_settings",
                    description: "Lists the accessibility settings a device has (see set_accessibility) and which of them are on.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                let options = AccessibilityOption.allCases.filter { $0.isSupported(for: device) }
                guard !options.isEmpty else { throw MCPToolError("An iPhone or iPad on a cable has no accessibility settings to switch from here.") }
                let on = await tools.accessibility(of: device)
                return .text(options.map { "\($0.rawValue): \(on.contains($0) ? "on" : "off")" }.joined(separator: "\n"))
            },
            MCPTool(name: "set_show_taps",
                    description: "Shows a dot where the screen is touched, for recordings: in Deckhand\u{2019}s mirror under the pointer (taps made by the "
                        + "`tap` tool draw none), and on Android the system\u{2019}s own dots for a finger on the device.",
                    properties: ["device": Schema.device, "enabled": Schema.boolean("true to show touches.")],
                    required: ["enabled"]) { arguments in
                let device = try await device(arguments)
                return try await perform(.showTaps(enabled: try arguments.bool("enabled", default: true)), on: device, ok: "Done.")
            },
            MCPTool(name: "reboot", description: "Restarts an Android device or emulator without shutting it down first, shuts an iOS simulator down and boots it again, or restarts an iPhone.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                let result = try await perform(.reboot, on: device, ok: "Rebooting.")
                input.stop(device)
                return result
            },
            MCPTool(name: "start_recording",
                    description: "Starts recording the device's screen to a video file in Deckhand's capture folder (Settings). One "
                        + "recording for each device; stop_recording ends it and says where the file is.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                guard await !tools.isRecording(device) else { throw MCPToolError("\(device.name) is already being recorded.") }
                return try await perform(.startRecording, on: device, ok: "Recording \(device.name).")
            },
            MCPTool(name: "stop_recording", description: "Ends the recording of a device and gives the path of the video.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                guard let path = await tools.recordings[device.id] else {
                    throw MCPToolError("\(device.name) is not being recorded.")
                }
                let result = try await perform(.stopRecording, on: device, ok: "Stopped.")
                // an Android recording is converted to an MP4 when it stops: the file is the MP4, with what the conversion saved
                let saved = await tools.lastRecording(of: device) ?? path
                let said = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
                let message = said.replacingOccurrences(of: (saved as NSString).lastPathComponent, with: saved)
                return .text(message.hasPrefix("Saved ") ? message : "Saved \(saved)")
            },
            MCPTool(name: "make_gif",
                    description: "Makes a GIF of a video file on this Mac, such as a recording from stop_recording, and puts it next to the video. "
                        + "A GIF is 256 colours and big, so it is narrower and slower than the video: 320 pixels wide and 10 frames a second by "
                        + "default. Needs ffmpeg (brew install ffmpeg).",
                    properties: ["path": Schema.string("The absolute path of the video."),
                                 "width": Schema.integer("Pixels across. Default 320."),
                                 "fps": Schema.integer("Frames a second. Default 10.")],
                    required: ["path"]) { arguments in
                let path = try arguments.string("path")
                guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                    throw MCPToolError("path is the absolute path of a video that exists.")
                }
                let gif = try await tools.makeGIF(of: path, width: try arguments.optionalInt("width") ?? 320,
                                                  fps: try arguments.optionalInt("fps") ?? 10)
                let size = (try? FileManager.default.attributesOfItem(atPath: gif)[.size] as? Int) ?? nil
                return .text("Saved \(gif)" + (size.map { String(format: " (%.1f MB)", Double($0) / 1_000_000) } ?? ""))
            },
            MCPTool(name: "adb_shell",
                    description: "Runs a command in the shell of an Android device (adb shell) and returns what it printed. For what no "
                        + "other tool does: dumpsys, settings, am, pm, content, input. It can change or delete anything the shell "
                        + "can reach. A simulator has no such shell.",
                    properties: ["device": Schema.device, "command": Schema.string("The command line, run by the device's sh."),
                                 "timeout_seconds": Schema.integer("Give up after this long. Default 30.")],
                    required: ["command"], destructive: true) { arguments in
                let device = try await device(arguments)
                guard device.platform == .android, let serial = device.serial else {
                    throw MCPToolError("adb_shell is for Android devices.")
                }
                guard let sdk = locateSDK() else { throw MCPToolError(AndroidSDK.notFound) }
                let command = try arguments.string("command")
                let limit = Duration.seconds(min(max(try arguments.optionalInt("timeout_seconds") ?? 30, 1), 300))
                let output = try await withDeadline(limit, "adb shell") {
                    try await runner.run(sdk.adbPath, ["-s", serial, "shell", command])
                }
                return .text(Self.clipped(output.isEmpty ? "(no output)" : output))
            }
        ]
    }

    func logTools() -> [MCPTool] {
        [
            MCPTool(name: "get_logs",
                    description: "Reads the latest lines of the device's log (logcat on Android, the unified log on a simulator), "
                        + "oldest first, with the app each came from. Use it after an action to see what the app said: crashes, "
                        + "errors, your own prints. A real iPhone has no readable log.",
                    properties: ["device": Schema.device,
                                 "lines": Schema.integer("How many matching lines. Default 200, at most 2000."),
                                 "query": Schema.string("Only lines that contain this (searches message, tag and app)."),
                                 "regex": Schema.boolean("Treat query as a regular expression."),
                                 "min_level": Schema.string("The lowest level to include. Default verbose.",
                                                            options: LogLevel.allCases.map { $0.title.lowercased() }),
                                 "app": Schema.string("Only lines of this app (package name, or the process name on iOS)."),
                                 "since_seconds": Schema.integer("Simulator only: how far back to look. Default 60. Android returns what its buffer holds.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                var filter = LogFilter(query: try arguments.optionalString("query") ?? "", isRegex: try arguments.bool("regex", default: false))
                guard filter.isValid else { throw MCPToolError("The query is not a valid regular expression.") }
                if let level = try arguments.optionalString("min_level") {
                    guard let parsed = LogLevel.allCases.first(where: { $0.title.lowercased() == level.lowercased() }) else {
                        throw MCPToolError("Unknown level “\(level)”. Use one of: " + LogLevel.allCases.map { $0.title.lowercased() }.joined(separator: ", "))
                    }
                    filter.minimumLevel = parsed
                }
                if let app = try arguments.optionalString("app"), !app.isEmpty { filter.apps = [app] }
                let limit = min(max(try arguments.optionalInt("lines") ?? 200, 1), 2000)
                let since = Duration.seconds(min(max(try arguments.optionalInt("since_seconds") ?? 60, 1), 3600))
                let entries = try await logs.read(device, limit: limit, since: since, filter: filter)
                guard !entries.isEmpty else { return .text("No log lines match.") }
                return .text(Self.clipped("\(entries.count) lines\n" + entries.map(\.line).joined(separator: "\n")))
            }
        ]
    }
}
