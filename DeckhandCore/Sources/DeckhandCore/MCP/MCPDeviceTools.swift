import Foundation

extension DeckhandMCP {
    func deviceTools() -> [MCPTool] {
        [
            MCPTool(name: "list_devices",
                    description: "Lists the iOS simulators, Android emulators and attached phones with their id, name, OS version and "
                        + "state (stopped, booting, running). Every other tool takes one of these as its “device”.",
                    readOnly: true) { _ in
                await devices.refresh()
                let running = await allDevices()
                let apps = inApp?.apps() ?? []
                let all = running.map { device -> JSONValue in
                    let described = Self.describe(device)
                    let names = apps.filter { $0.fits(device) }.map { app in app.runtime.map { "\(app.name) (\($0))" } ?? app.name }
                    guard !names.isEmpty, var entry = described.object else { return described }
                    // the apps that offer tools (app_tools), which are on this device or may be
                    entry["apps_with_tools"] = .array(names.map { .string($0) })
                    return .object(entry)
                }
                var errors: [String] = []
                for error in await [devices.iosError, devices.androidError, devices.physicalError] { if let error { errors.append(error) } }
                var result: [String: JSONValue] = ["devices": .array(all)]
                if !errors.isEmpty { result["problems"] = .array(errors.map { .string($0) }) }
                return .json(.object(result))
            },
            MCPTool(name: "device_start",
                    description: "Boots a simulator or emulator and, by default, waits until it is ready to use. Mode “headless” (the "
                        + "default: use it) opens no window, and Deckhand's own window can still show the device; “window” opens the "
                        + "Simulator app or the emulator's own window, only for when a person asks to watch there; “cold_boot” starts "
                        + "the device from nothing, without a saved snapshot.",
                    properties: ["device": Schema.device,
                                 "mode": Schema.string("Default headless.", options: ["headless", "window", "cold_boot"]),
                                 "wait": Schema.boolean("Wait until the device has booted. Default true."),
                                 "timeout_seconds": Schema.integer("How long to wait. Default 180.")]) { arguments in
                let device = try await device(arguments, running: false)
                if device.state == .running { return .text("\(device.name) is already running.") }
                let action: DeviceAction
                switch try arguments.optionalString("mode") ?? "headless" {
                case "window": action = .start
                case "headless": action = .startHeadless
                case "cold_boot": action = .coldBoot
                case let other: throw MCPToolError("Unknown mode “\(other)”")
                }
                try await run(action, on: device)
                guard try arguments.bool("wait", default: true) else { return .text("Starting \(device.name).") }
                return try await waitUntilBooted(device, timeout: .seconds(try arguments.optionalInt("timeout_seconds") ?? 180))
            },
            MCPTool(name: "device_restart",
                    description: "Stops a running simulator or emulator and starts it again from its saved state: its apps and data stay, "
                        + "and an emulator without a window comes back without one. Use it when the device is stuck, or after a change "
                        + "that needs it. By default waits until it is ready to use. device_start with “cold_boot” starts an emulator "
                        + "from nothing instead, and reboot restarts a phone.",
                    properties: ["device": Schema.device,
                                 "wait": Schema.boolean("Wait until the device has booted. Default true."),
                                 "timeout_seconds": Schema.integer("How long to wait. Default 180.")]) { arguments in
                let device = try await device(arguments)
                guard !device.isPhysical else {
                    throw MCPToolError("\(device.name) is a phone: device_restart is for simulators and emulators. reboot restarts a phone.")
                }
                try await run(.restart, on: device)
                input.stop(device)
                screen.geometry.forget(device)
                guard try arguments.bool("wait", default: true) else { return .text("Restarting \(device.name).") }
                return try await waitUntilBooted(device, timeout: .seconds(try arguments.optionalInt("timeout_seconds") ?? 180))
            },
            MCPTool(name: "device_info",
                    description: "What a device is, for a report or to name it: its name, kind, identifiers (UDID, or the adb serial and "
                        + "console port of an emulator), system and, for a running device, what it says of itself: the model, Android "
                        + "version and API level, CPU, screen size and density, the AVD name and the build of an Android device; the "
                        + "type, runtime and data folder of a simulator. Works on a device that is stopped, with what the list knows.",
                    properties: ["device": Schema.device], readOnly: true) { arguments in
                let device = try await device(arguments, running: false)
                let info = await DeviceInfoReader(runner: runner, locateSDK: locateSDK).read(device)
                return .json(.object([
                    "device": Self.describe(device),
                    "info": .array(info.entries.map { .object(["label": .string($0.label), "value": .string($0.value)]) })
                ]))
            },
            MCPTool(name: "device_stop", description: "Shuts a running simulator or emulator down.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                try await run(.stop, on: device)
                input.stop(device)
                screen.geometry.forget(device)
                return .text("\(device.name) stopped.")
            },
            MCPTool(name: "device_erase",
                    description: "Erases all content and settings of a simulator or emulator: apps, data and accounts are gone. An "
                        + "emulator starts again afterwards; a simulator stays shut down.",
                    properties: ["device": Schema.device], destructive: true) { arguments in
                let device = try await device(arguments, running: false)
                try await run(.erase, on: device)
                input.stop(device)
                screen.geometry.forget(device)
                return .text("\(device.name) erased.")
            }
        ]
    }

    @MainActor
    func run(_ action: DeviceAction, on device: Device) async throws {
        await devices.perform(action, on: device)
        if let failure = devices.rowErrors[device.id] { throw MCPToolError(failure) }
    }

    /// Polls until the device is up. An emulator is listed as running a while before Android has finished starting, so
    /// it is asked too.
    @MainActor
    func waitUntilBooted(_ started: Device, timeout: Duration) async throws -> MCPToolResult {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            await devices.refresh()
            if let current = devices.device(id: started.id), current.state == .running, await bootCompleted(current) {
                return .text("\(current.name) is ready.")
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw MCPToolError("\(started.name) did not finish starting within \(Int(timeout / .seconds(1))) seconds. "
            + "It may still be starting: list_devices shows its state.")
    }

    private func bootCompleted(_ device: Device) async -> Bool {
        guard device.platform == .android, let serial = device.serial, let sdk = locateSDK() else { return true }
        let output = try? await runner.run(sdk.adbPath, ["-s", serial, "shell", "getprop", "sys.boot_completed"])
        return output?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }
}
