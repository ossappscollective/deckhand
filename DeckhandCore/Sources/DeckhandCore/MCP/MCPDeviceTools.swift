import Foundation

extension DeckhandMCP {
    func deviceTools() -> [MCPTool] {
        [
            MCPTool(name: "list_devices",
                    description: "Lists the iOS simulators, Android emulators and attached phones with their id, name, OS version and "
                        + "state (stopped, booting, running). Every other tool takes one of these as its “device”.",
                    readOnly: true) { _ in
                await devices.refresh()
                let all = await allDevices().map(Self.describe)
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
    private func run(_ action: DeviceAction, on device: Device) async throws {
        await devices.perform(action, on: device)
        if let failure = devices.rowErrors[device.id] { throw MCPToolError(failure) }
    }

    /// Polls until the device is up. An emulator is listed as running a while before Android has finished starting, so
    /// it is asked too.
    @MainActor
    private func waitUntilBooted(_ started: Device, timeout: Duration) async throws -> MCPToolResult {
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
