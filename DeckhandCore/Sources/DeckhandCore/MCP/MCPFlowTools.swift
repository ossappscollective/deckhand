import Foundation

extension DeckhandMCP {
    func flowTools() -> [MCPTool] {
        [
            MCPTool(name: "flow_record_start",
                    description: "Starts writing down what is done on a device, as a flow: every tap, swipe, text and key, by you through the tools "
                        + "or by the person at the mirror. A tap says the element that was there (its text or id) when it can, so the "
                        + "flow still works on another screen size. flow_export turns it into a Maestro test. Starting again begins a new flow.",
                    properties: ["device": Schema.device,
                                 "app": Schema.string("The app the flow is about (its id). Default: the app in front now.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let app = try arguments.optionalString("app")
                await flows.start(on: device, app: app)
                return .text("Recording \(device.name). Use the tools as usual; flow_record_stop ends it.")
            },
            MCPTool(name: "flow_record_stop",
                    description: "Ends the recording and says what it has. The flow stays for flow_steps, flow_export and flow_replay.",
                    readOnly: true) { _ in
                await flows.stop()
                let steps = await flows.steps
                return .text("Recorded \(steps.count) steps.\n" + Self.list(steps))
            },
            MCPTool(name: "flow_steps", description: "The steps of the flow now, numbered.", readOnly: true) { _ in
                let steps = await flows.steps
                return .text(steps.isEmpty ? "No steps. flow_record_start begins a recording." : Self.list(steps))
            },
            MCPTool(name: "flow_export",
                    description: "The flow as a test file. maestro: a Maestro YAML (https://maestro.mobile.dev) that runs on iOS and Android; "
                        + "json: Deckhand's own file, which flow_import and flow_replay take. With `path` it is written there too.",
                    properties: ["format": Schema.string("maestro or json. Default maestro.", options: ["maestro", "json"]),
                                 "path": Schema.string("An absolute path to write to, ending in .yaml, .yml or .json. It must not exist yet.")],
                    readOnly: true) { arguments in
                let format = try arguments.optionalString("format") ?? "maestro"
                let (text, flow) = await (format == "json" ? flows.flowJSON : flows.maestro, flows.flow)
                guard !flow.steps.isEmpty else { throw MCPToolError("There is nothing to export. flow_record_start begins a recording.") }
                guard format == "maestro" || format == "json" else { throw MCPToolError("format is maestro or json.") }
                if let path = try arguments.optionalString("path") {
                    let url = URL(fileURLWithPath: path)
                    guard path.hasPrefix("/"), ["yaml", "yml", "json"].contains(url.pathExtension.lowercased()) else {
                        throw MCPToolError("path is absolute and ends in .yaml, .yml or .json.")
                    }
                    guard !FileManager.default.fileExists(atPath: path) else { throw MCPToolError("\(path) exists already.") }
                    try await run { try text.write(to: url, atomically: true, encoding: .utf8) }
                    return .text("Wrote \(path).\n\n" + text)
                }
                return .text(text)
            },
            MCPTool(name: "flow_import",
                    description: "Puts a flow in place of the one now: the JSON that flow_export gave. Then flow_replay plays it.",
                    properties: ["json": Schema.string("The flow, as JSON.")], required: ["json"], readOnly: true) { arguments in
                let flow = try await run { try Flow.from(json: Data(try arguments.string("json").utf8)) }
                await flows.load(flow)
                return .text("Loaded \(flow.steps.count) steps.\n" + Self.list(flow.steps))
            },
            MCPTool(name: "flow_replay",
                    description: "Does the steps of the flow again on a device, one after the other, and stops at the first that fails. An element "
                        + "is looked for by its text or id and tapped where it is now; the recorded point is the fallback.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                let count = try await run { try await flows.playAndWait(on: device) }
                return .text("Played \(count) steps on \(device.name).")
            }
        ]
    }

    static func list(_ steps: [FlowStep]) -> String {
        steps.enumerated().map { "\($0.offset + 1). \($0.element.summary)" }.joined(separator: "\n")
    }

    /// A flow that does not read, or a step that fails, is the tool's own error.
    private func run<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as FlowError {
            throw MCPToolError(error.description)
        } catch let error as DecodingError {
            throw MCPToolError("That is not a flow: \(ErrorMessage.friendly(error))")
        }
    }
}
