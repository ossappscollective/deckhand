import Foundation

extension DeckhandMCP {
    func networkTools() -> [MCPTool] {
        [
            MCPTool(name: "network_start",
                    description: "Starts recording the HTTP(S) traffic of a device through Deckhand's proxy, and sets the device up for it: "
                        + "trusts Deckhand's certificate (so HTTPS can be read) and points the device at the proxy. Takes a few "
                        + "seconds. For a simulator it also switches on the Mac's web proxy until capturing stops. A real iPhone "
                        + "needs steps by hand, which are returned. Read the traffic with network_requests.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                await network.setUp(device)
                let note = await network.setupMessage
                guard await network.isCapturing(device) else {
                    throw MCPToolError(note ?? "Could not start capturing \(device.name).")
                }
                let port = await network.port
                return .text("Capturing \(device.name) through the proxy on port \(port)."
                             + (note.map { "\n\($0)" } ?? "")
                             + "\nOnly traffic that starts from now on is seen: restart the app if it keeps connections open.")
            },
            MCPTool(name: "network_stop",
                    description: "Stops recording a device's traffic and puts its proxy settings back. The requests recorded so far stay "
                        + "readable until network_clear.",
                    properties: ["device": Schema.device]) { arguments in
                let device = try await device(arguments)
                guard await network.isCapturing(device) else { return .text("\(device.name) is not being captured.") }
                await network.stopCapture(device)
                return .text("Stopped capturing \(device.name).")
            },
            MCPTool(name: "network_requests",
                    description: "Lists the recorded requests, oldest first: id, method, status, URL, time, size and the app that sent "
                        + "each. network_request shows one in full. To see only what is new, pass the highest id from the last call as "
                        + "after_id.",
                    properties: ["device": Schema.string("Only this device's requests. Default: all."),
                                 "query": Schema.string("Only requests whose URL, method, app or status contains this."),
                                 "search_in": Schema.string("Where query looks, besides the URL. Default url.",
                                                            options: ["url", "headers", "body"]),
                                 "method": Schema.string("Only this method, e.g. POST."),
                                 "status": Schema.string("Only this class of status: 2xx, 3xx, 4xx, 5xx, or failed.",
                                                         options: ["2xx", "3xx", "4xx", "5xx", "failed"]),
                                 "app": Schema.string("Only requests of this app."),
                                 "after_id": Schema.integer("Only requests with a higher id than this."),
                                 "limit": Schema.integer("Most requests to list, the latest ones. Default 50, at most 500."),
                                 "include_tunnels": Schema.boolean("Also list connections that were not decrypted. Default false.")],
                    readOnly: true) { arguments in
                var deviceId: String?
                if try arguments.optionalString("device") != nil { deviceId = try await device(arguments, running: false).id }
                var filter = HTTPFilter(query: try arguments.optionalString("query") ?? "",
                                        hidesTunnels: !(try arguments.bool("include_tunnels", default: false)))
                switch try arguments.optionalString("search_in") ?? "url" {
                case "headers": filter.scopes = [.url, .headers]
                case "body": filter.scopes = [.url, .body]
                default: break
                }
                if let method = try arguments.optionalString("method") { filter.methods = [method.uppercased()] }
                if let status = try arguments.optionalString("status") {
                    switch status {
                    case "2xx": filter.statusClasses = [2]
                    case "3xx": filter.statusClasses = [3]
                    case "4xx": filter.statusClasses = [4]
                    case "5xx": filter.statusClasses = [5]
                    case "failed": filter.statusClasses = [0]
                    default: throw MCPToolError("Status is one of 2xx, 3xx, 4xx, 5xx, failed.")
                    }
                }
                if let app = try arguments.optionalString("app") { filter.apps = [app] }
                let after = try arguments.optionalInt("after_id") ?? 0
                let limit = min(max(try arguments.optionalInt("limit") ?? 50, 1), 500)
                let flows = await network.capturedFlows(matching: filter, deviceId: deviceId).filter { $0.id > after }
                guard !flows.isEmpty else {
                    let capturing = await network.isRunning
                    return .text(capturing ? "No requests yet." : "No requests. Nothing is being captured: start with network_start.")
                }
                let shown = flows.suffix(limit)
                let header = "\(flows.count) requests" + (flows.count > shown.count ? ", the latest \(shown.count):" : ":")
                return .text(Self.clipped(([header] + shown.map(Self.line)).joined(separator: "\n")))
            },
            MCPTool(name: "network_request",
                    description: "One recorded request in full: headers and bodies (decoded, JSON indented; binary bodies are only "
                        + "described), timing and any error.",
                    properties: ["id": Schema.integer("The request's id from network_requests."),
                                 "max_body_bytes": Schema.integer("Cut each body at this size. Default 20000, at most 500000."),
                                 "bodies": Schema.boolean("Include the bodies. Default true.")],
                    required: ["id"], readOnly: true) { arguments in
                let id = try arguments.int("id")
                guard let flow = await network.capturedFlow(id: id) else { throw MCPToolError("No request has the id \(id).") }
                let limit = min(max(try arguments.optionalInt("max_body_bytes") ?? 20_000, 500), 500_000)
                return .text(Self.clipped(Self.detail(flow, bodies: try arguments.bool("bodies", default: true), limit: limit),
                                          limit: 600_000))
            },
            MCPTool(name: "network_clear", description: "Forgets every recorded request.", destructive: true) { _ in
                await network.clear()
                return .text("Cleared.")
            },
            MCPTool(name: "network_conditions",
                    description: "Slows a device's network down or cuts it, to test slow connections and offline behaviour. Presets: "
                        + NetworkConditions.presets.map(\.name).joined(separator: ", ")
                        + ". Or give latency_ms, down_kbps and up_kbps. An emulator is slowed by the emulator itself; a simulator "
                        + "or phone through Deckhand's proxy, which this starts (and ends again at “No Limit”).",
                    properties: ["device": Schema.device,
                                 "preset": Schema.string("A preset name. “No Limit” lifts it.", options: NetworkConditions.presets.map(\.name)),
                                 "latency_ms": Schema.integer("Added delay for each request, in milliseconds."),
                                 "down_kbps": Schema.integer("Download speed limit in kilobits per second."),
                                 "up_kbps": Schema.integer("Upload speed limit in kilobits per second."),
                                 "offline": Schema.boolean("No connection at all.")]) { arguments in
                let device = try await device(arguments)
                let conditions: NetworkConditions
                if let name = try arguments.optionalString("preset") {
                    guard let preset = NetworkConditions.presets.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                        throw MCPToolError("Unknown preset “\(name)”. Use one of: " + NetworkConditions.presets.map(\.name).joined(separator: ", "))
                    }
                    conditions = preset
                } else {
                    conditions = NetworkConditions(name: "Custom", latencyMs: max(try arguments.optionalInt("latency_ms") ?? 0, 0),
                                                   downKbps: max(try arguments.optionalInt("down_kbps") ?? 0, 0),
                                                   upKbps: max(try arguments.optionalInt("up_kbps") ?? 0, 0),
                                                   offline: try arguments.bool("offline", default: false))
                }
                await network.setConditions(conditions, for: device)
                guard await network.conditions(for: device) == conditions else {
                    throw MCPToolError(await network.setupMessage ?? "Could not change the network of \(device.name).")
                }
                let note = await network.setupMessage
                return .text("\(device.name): \(conditions.name) (\(conditions.summary))." + (note.map { "\n\($0)" } ?? ""))
            }
        ]
    }

    static func line(_ flow: HTTPFlow) -> String {
        var parts = ["#\(flow.id)", flow.method, flow.statusText, flow.urlString]
        if let duration = flow.duration { parts.append("\(Int(duration * 1000))ms") }
        if flow.responseBodySize > 0 { parts.append(ByteCountFormatter.string(fromByteCount: Int64(flow.responseBodySize), countStyle: .file)) }
        if !flow.kind.isEmpty { parts.append(flow.kind) }
        parts.append(flow.appName)
        if let error = flow.error { parts.append("error: \(error)") }
        return parts.joined(separator: "  ")
    }

    static func detail(_ flow: HTTPFlow, bodies: Bool, limit: Int) -> String {
        var sections = [line(flow)]
        sections.append("--- request\n" + FlowFormatter.requestHead(of: flow))
        if bodies { sections.append(bodyText(FlowFormatter.requestBody(of: flow), mime: flow.requestContentType,
                                             total: flow.requestBodySize, limit: limit)) }
        let head = FlowFormatter.responseHead(of: flow)
        if !head.isEmpty {
            sections.append("--- response\n" + head)
            if bodies { sections.append(bodyText(FlowFormatter.responseBody(of: flow), mime: flow.responseContentType,
                                                 total: flow.responseBodySize, limit: limit)) }
        }
        if let error = flow.error { sections.append("--- error\n\(error)") }
        return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private static func bodyText(_ data: Data, mime: String?, total: Int, limit: Int) -> String {
        let type = mime?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) }
        switch FlowFormatter.kind(of: data, mimeType: type) {
        case .empty: return ""
        case .image, .binary: return "(\(type ?? "binary") body, \(total) bytes)"
        case .json, .html, .xml, .text:
            let text = FlowFormatter.prettyJSON(data) ?? String(decoding: data, as: UTF8.self)
            let note = text.utf8.count > limit || total > data.count ? "\n… body cut (\(total) bytes in all)" : ""
            return String(text.prefix(limit)) + note
        }
    }
}
