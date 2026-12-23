import Foundation

extension DeckhandMCP {
    func inAppTools() -> [MCPTool] {
        guard let inApp else { return [] }
        return [
            MCPTool(name: "app_tools",
                    description: "The tools that the apps running on the devices offer, which app_call runs INSIDE the app: open a screen "
                        + "with given data, navigate, read or seed its state, check something. A development build of the app connects "
                        + "to Deckhand by itself when “App tools” is on in Settings (the app's own docs say how); nothing is listed "
                        + "until it does. Each app says its name, platform, the device it runs on when it can be told, and its tools "
                        + "with what each one does.",
                    properties: ["device": Schema.string("Only the apps on this device: its id, serial or name, as list_devices shows them."),
                                 "app": Schema.string("Only the apps whose name contains this, or with this id.")],
                    readOnly: true) { arguments in
                let device = try await optionalDevice(arguments)
                var apps = inApp.apps()
                if let reference = try arguments.optionalString("app"), !reference.isEmpty { apps = apps.filter { $0.matches(reference) } }
                if let device { apps = apps.filter { $0.fits(device) } }
                guard !apps.isEmpty else { return .text(AppToolsSelection.noApp) }
                let known = await allDevices()
                return .json(["apps": .array(apps.map { Self.describe($0, devices: known) })])
            },
            MCPTool(name: "app_call",
                    description: "Calls a tool of an app, inside the app, and returns what it returns (app_tools lists the tools and what "
                        + "they do). `args` are the arguments the tool takes, in order. With one app connected nothing else is needed; "
                        + "with several, say the “device” or the “app”. A picture a tool returns comes back as an image. The call may "
                        + "change the app's state, so it is not a read-only tool.",
                    properties: ["tool": Schema.string("The name of the tool, as app_tools lists it."),
                                 "args": ["type": "array", "description": "The arguments of the tool, in order. Default none."],
                                 "device": Schema.string("The device the app runs on: its id, serial or name, as list_devices shows them."),
                                 "app": Schema.string("The app: its name (a part is enough) or its id."),
                                 "timeout_seconds": Schema.integer("How long to wait for the answer. Default 30."),
                                 "expect": ["description": "A check: the call fails unless the tool answers exactly this JSON (numbers by value). While a flow is recorded it is kept as a check step."],
                                 "contains": Schema.string("A check: the call fails unless the answer contains this text. While a flow is recorded it is kept as a check step.")],
                    required: ["tool"]) { arguments in
                let tool = try arguments.string("tool")
                let args = try Self.callArguments(arguments)
                let timeout = max(1, try arguments.optionalInt("timeout_seconds") ?? 30)
                let device = try await optionalDevice(arguments)
                let known = await allDevices()
                let app = try AppToolsSelection.choose(inApp.apps(), device: device, reference: try arguments.optionalString("app"),
                                                       label: { candidate in Self.deviceName(of: candidate, in: known).map { "\(candidate.name) on \($0.name)" } ?? candidate.name })
                guard app.tools.contains(where: { $0.name == tool }) else {
                    throw MCPToolError("“\(app.name)” has no tool “\(tool)”. It offers: " + app.tools.map(\.name).joined(separator: ", "))
                }
                let equals = arguments.values["expect"].flatMap { $0 == .null ? nil : $0 }
                let contains = try arguments.optionalString("contains")
                let result: AppToolsCallResult
                do {
                    result = try await inApp.call(appId: app.id, tool: tool, args: args, timeout: .seconds(timeout))
                } catch let error as AppToolsError {
                    throw MCPToolError(error.description)
                }
                guard FlowStep.meets(result.value, equals: equals, contains: contains) else {
                    throw MCPToolError("“\(tool)” answered \(result.value?.text ?? "nothing"), not what was expected")
                }
                // a call made while a flow is recorded on the device the app is on is a step of the flow
                if let recorded = await flows.device, app.fits(recorded) {
                    await flows.noteAppCall(tool: tool, args: args, on: recorded, equals: equals, contains: contains)
                }
                return Self.render(result)
            },
            MCPTool(name: "app_events",
                    description: "What apps announced on their own (an `event` message: a route change, a log line, a state change), "
                        + "oldest first, the last 200 at most.",
                    properties: ["limit": Schema.integer("Most events to list. Default 50."),
                                 "app": Schema.string("Only the apps whose name contains this, or with this id.")],
                    readOnly: true) { arguments in
                var events = inApp.events(limit: 200)
                if let reference = try arguments.optionalString("app"), !reference.isEmpty {
                    events = events.filter { $0.appId.lowercased() == reference.lowercased() || $0.appName.lowercased().contains(reference.lowercased()) }
                }
                events = Array(events.suffix(max(1, try arguments.optionalInt("limit") ?? 50)))
                guard !events.isEmpty else { return .text("No app has announced anything since Deckhand started.") }
                let formatter = ISO8601DateFormatter()
                return .text(events.map { event in
                    let app = event.appRuntime.map { "\(event.appName) (\($0))" } ?? event.appName
                    var line = "\(formatter.string(from: event.date))  \(app)  \(event.name)"
                    if let data = event.data { line += "  " + data.text }
                    return line
                }.joined(separator: "\n"))
            }
        ]
    }

    /// The device an argument names, when it names one: tools that work on an app do not need one.
    @MainActor
    private func optionalDevice(_ arguments: MCPArguments) async throws -> Device? {
        guard try arguments.optionalString("device") != nil else { return nil }
        return try await device(arguments, running: false)
    }

    /// Calls a tool of the app on a device for a flow: what the flow needs from it is its answer, and errors a person can read.
    static func callAppTool(on server: AppToolsServer, device: Device, tool: String, args: [JSONValue]) async throws -> JSONValue? {
        do {
            let app = try AppToolsSelection.choose(server.apps(), device: device, reference: nil)
            return try await server.call(appId: app.id, tool: tool, args: args).value
        } catch let error as MCPToolError {
            throw FlowAppError(error.message)
        } catch let error as AppToolsError {
            throw FlowAppError(error.description)
        }
    }

    static func callArguments(_ arguments: MCPArguments) throws -> [JSONValue] {
        guard let value = arguments.values["args"], value != .null else { return [] }
        guard let list = value.array else { throw MCPToolError("Argument “args” must be a list") }
        return list
    }

    /// The Deckhand device an app is on, when it says which.
    static func deviceName(of app: AppToolsApp, in devices: [Device]) -> (name: String, device: Device)? {
        let found = devices.first { app.isPinned(to: $0) }
        return found.map { ($0.name, $0) }
    }

    static func describe(_ app: AppToolsApp, devices: [Device]) -> JSONValue {
        var entry: [String: JSONValue] = [
            "id": .string(app.id), "name": .string(app.name), "platform": .string(app.platform),
            "tools": .array(app.tools.map { tool in
                var item: [String: JSONValue] = ["name": .string(tool.name)]
                if let description = tool.description { item["description"] = .string(description) }
                return .object(item)
            })
        ]
        if let runtime = app.runtime { entry["runtime"] = .string(runtime) }
        if let device = deviceName(of: app, in: devices) { entry["device"] = .string(device.name) }
        return .object(entry)
    }

    /// What a tool returned: a picture as an image, the rest and the errors the app logged as text.
    static func render(_ result: AppToolsCallResult) -> MCPToolResult {
        var content: [MCPContent] = []
        if let value = result.value, value != .null {
            if let image = AppToolsImage.split(value) {
                content.append(.image(image.data, mimeType: image.mimeType))
                if let rest = image.rest { content.append(.text(rest.prettyText)) }
            } else if let text = value.string {
                content.append(.text(text))
            } else {
                content.append(.text(value.prettyText))
            }
        }
        if !result.logs.isEmpty {
            content.append(.text("The app logged while it ran:\n" + result.logs.map { entry in
                entry["message"]?.string.map { "\(entry["level"]?.string ?? "error"): \($0)" } ?? entry.text
            }.joined(separator: "\n")))
        }
        if content.isEmpty { content.append(.text("Done: the tool returned nothing.")) }
        return MCPToolResult(content)
    }
}
