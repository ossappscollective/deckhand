import Foundation

/// What a run of script flows is asked: by the MCP tool `app_flow_run`, and by `deckhand flow run` over HTTP.
public struct ScriptFlowRequest: Decodable, Sendable, Equatable {
    /// A flow file, or a directory with `*.flow.mjs` files. A path is read on this Mac.
    public var path: String?
    /// The flow itself, instead of a file.
    public var source: String?
    public var device: String?
    public var app: String?
    public var strict: Bool?
    public var bail: Bool?
    public var keep: Bool?
    /// `process.env` of the flows.
    public var env: [String: String]?

    public init(path: String? = nil, source: String? = nil, device: String? = nil, app: String? = nil, strict: Bool? = nil,
                bail: Bool? = nil, keep: Bool? = nil, env: [String: String]? = nil) {
        self.path = path
        self.source = source
        self.device = device
        self.app = app
        self.strict = strict
        self.bail = bail
        self.keep = keep
        self.env = env
    }
}

extension DeckhandMCP {
    func scriptFlowTools() -> [MCPTool] {
        guard inApp != nil else { return [] }
        return [
            MCPTool(name: "app_flow_run",
                    description: "Runs flow files (`*.flow.mjs`, the format of agent-bridge: `export default async ({ step, call, expect }) => {…}`) "
                        + "against an app that offers tools (app_tools), in Deckhand itself and with nothing in between: each call goes straight to "
                        + "the app, in milliseconds. A step is `step(label, tool, ...args)`, and `expect.text`, `expect.gone`, `expect.route` and "
                        + "`expect.result(tool, args, match)` check the screen and the app; the app's state is put back with bridge.restore after "
                        + "each flow, pass or fail. Give a `path` (a file, or a directory run in name order) or the `source` of one flow. Returns the "
                        + "table of steps with their times, and fails when a flow does. A flow cannot import: it gets call, step, expect, scenarios "
                        + "and the globals console, process.env, setTimeout and performance.",
                    properties: ["path": Schema.string("A flow file or a directory of *.flow.mjs files on this Mac."),
                                 "source": Schema.string("The code of one flow, instead of a path."),
                                 "device": Schema.string("The device the app runs on: its id, serial or name, as list_devices shows them."),
                                 "app": Schema.string("The app: its name (a part is enough) or its id."),
                                 "strict": Schema.boolean("Fail a flow when the app logged an error while it ran."),
                                 "bail": Schema.boolean("Stop at the first flow that fails."),
                                 "keep": Schema.boolean("Do not run bridge.restore afterwards, to look at what the flow left."),
                                 "env": ["type": "object", "description": "What process.env holds in the flows (strings), such as BRIDGE_FLOW_ANIMATIONS."]]) { arguments in
                var env: [String: String] = [:]
                for (key, value) in arguments.values["env"]?.object ?? [:] { env[key] = value.string ?? value.text }
                let request = ScriptFlowRequest(path: try arguments.optionalString("path"), source: try arguments.optionalString("source"),
                                                device: try arguments.optionalString("device"), app: try arguments.optionalString("app"),
                                                strict: try arguments.optionalBool("strict"), bail: try arguments.optionalBool("bail"),
                                                keep: try arguments.optionalBool("keep"), env: env)
                let (text, passed) = try await runScriptFlows(request)
                return MCPToolResult([.text(Self.clipped(text))], isError: !passed)
            }
        ]
    }

    /// Runs the flows a request names against the app it names, and gives the table and whether every flow passed.
    public func runScriptFlows(_ request: ScriptFlowRequest) async throws -> (text: String, passed: Bool) {
        guard let inApp else {
            throw MCPToolError("App tools are off: turn them on in Settings › MCP › App tools, then start the app.")
        }
        let device: Device?
        if let reference = request.device {
            device = try await self.device(MCPArguments(["device": .string(reference)]), running: false)
        } else {
            device = nil
        }
        let app = try AppToolsSelection.choose(inApp.apps(), device: device, reference: request.app)
        var flows: [(file: String, source: String)] = []
        if let source = request.source {
            flows = [(file: "inline.flow.mjs", source: source)]
        } else if let path = request.path {
            do {
                for url in try ScriptFlows.files(at: path) {
                    flows.append((url.path, try String(contentsOf: url, encoding: .utf8)))
                }
            } catch let error as ScriptFlowError {
                throw MCPToolError(error.message)
            } catch {
                throw MCPToolError("A flow could not be read: \(ErrorMessage.friendly(error))")
            }
        } else {
            throw MCPToolError("Give a “path” (a flow file or a directory) or the “source” of a flow.")
        }
        let engine = ScriptFlowEngine(tools: app.tools.map(\.name), call: Self.scriptCaller(inApp, appId: app.id))
        let options = ScriptFlowOptions(strict: request.strict ?? false, keep: request.keep ?? false, env: request.env ?? [:])
        let runs = await ScriptFlows.run(flows, engine: engine, options: options, bail: request.bail ?? false)
        return (ScriptFlows.report(runs), ScriptFlows.passed(runs))
    }

    /// What the HTTP endpoint of `deckhand flow run` does with a request body: the table, and whether every flow passed.
    public func flowRunner() -> @Sendable (Data) async -> (text: String, passed: Bool) {
        { body in
            do {
                let request = try JSONDecoder().decode(ScriptFlowRequest.self, from: body)
                return try await self.runScriptFlows(request)
            } catch let error as MCPToolError {
                return (error.message, false)
            } catch is DecodingError {
                return ("The body is JSON with a path or a source: {\"path\": \"flows/\"}", false)
            } catch {
                return (ErrorMessage.friendly(error), false)
            }
        }
    }

    /// Calls the tools of one app for a flow, and times each round trip.
    static func scriptCaller(_ server: AppToolsServer, appId: String) -> ScriptFlowEngine.Caller {
        { tool, args in
            let began = ContinuousClock.now
            func milliseconds() -> Double {
                let elapsed = ContinuousClock.now - began
                return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            }
            do {
                let result = try await server.call(appId: appId, tool: tool, args: args, timeout: .seconds(30))
                return ScriptCallOutcome(value: result.value, milliseconds: milliseconds(), logs: result.logs)
            } catch AppToolsError.failed(let message) {
                return ScriptCallOutcome(milliseconds: milliseconds(), failure: (message, true))
            } catch AppToolsError.failedWithLogs(let message, let logs) {
                return ScriptCallOutcome(milliseconds: milliseconds(), logs: logs, failure: (message, true))
            } catch {
                let message = (error as? AppToolsError)?.description ?? ErrorMessage.friendly(error)
                return ScriptCallOutcome(milliseconds: milliseconds(), failure: (message, false))
            }
        }
    }
}
