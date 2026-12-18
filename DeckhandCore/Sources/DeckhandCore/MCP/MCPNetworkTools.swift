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
            MCPTool(name: "network_rules",
                    description: "Lists the rules of the proxy (mock, map to a local file, block, delay) with their id, whether they are on, "
                        + "what they match, what they do and how many requests they have used. Rules apply to the devices being captured "
                        + "(network_start), in this order, and the first that matches wins.",
                    readOnly: true) { _ in
                let rules = await network.rules
                guard !rules.isEmpty else { return .text("No rules. network_mock, network_block, network_delay and network_map_local add one.") }
                var lines: [String] = []
                for rule in rules {
                    let hits = await network.hits(of: rule)
                    lines.append("\(rule.id.uuidString.prefix(8))  \(rule.isEnabled ? "on " : "off")  \(rule.method.map { $0 + " " } ?? "")\(rule.pattern)  →  \(rule.actionSummary)  (\(hits) used)")
                }
                return .text(lines.joined(separator: "\n"))
            },
            MCPTool(name: "network_mock",
                    description: "Adds a rule that answers matching requests with a response of your own, without asking the server: to test an "
                        + "error, an empty list, a slow or odd answer. The pattern matches the address with * for any text "
                        + "(https://api.example.com/v1/users/*, or */login), optionally only for one method. It applies to the devices "
                        + "being captured (network_start); remove it with network_remove_rule.",
                    properties: ["url_pattern": Schema.string("The address, with * for any text."),
                                 "method": Schema.string("Only this method, e.g. POST. Default: any."),
                                 "status": Schema.integer("The status code. Default 200."),
                                 "body": Schema.string("The body, as text (JSON, for example)."),
                                 "content_type": Schema.string("Default application/json."),
                                 "headers": .object(["type": "object", "description": "More headers: {\"Name\": \"value\"}",
                                                     "additionalProperties": ["type": "string"]]),
                                 "name": Schema.string("A name for the rule, for the list.")],
                    required: ["url_pattern"]) { arguments in
                var headers = [HTTPHeader("Content-Type", try arguments.optionalString("content_type") ?? "application/json")]
                for (name, value) in (arguments.values["headers"]?.object ?? [:]).sorted(by: { $0.key < $1.key }) {
                    headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    headers.append(HTTPHeader(name, value.string ?? value.text))
                }
                let status = try arguments.optionalInt("status") ?? 200
                guard (100...599).contains(status) else { throw MCPToolError("A status is 100 to 599.") }
                let rule = NetworkRule(name: try arguments.optionalString("name") ?? "", method: try arguments.optionalString("method"),
                                       pattern: try arguments.string("url_pattern"),
                                       action: .respond(MockResponse(status: status, headers: headers,
                                                                     body: Data((try arguments.optionalString("body") ?? "").utf8))))
                await network.addRule(rule)
                return .text(await Self.ruleAdded(rule, network))
            },
            MCPTool(name: "network_block",
                    description: "Adds a rule that fails matching requests as a dropped connection does: to test how the app copes when a "
                        + "service is unreachable. Applies to the devices being captured.",
                    properties: ["url_pattern": Schema.string("The address, with * for any text."),
                                 "method": Schema.string("Only this method. Default: any."),
                                 "name": Schema.string("A name for the rule.")], required: ["url_pattern"]) { arguments in
                let rule = NetworkRule(name: try arguments.optionalString("name") ?? "", method: try arguments.optionalString("method"),
                                       pattern: try arguments.string("url_pattern"), action: .block)
                await network.addRule(rule)
                return .text(await Self.ruleAdded(rule, network))
            },
            MCPTool(name: "network_delay",
                    description: "Adds a rule that holds matching requests for a while before they go to the server, to test slow endpoints "
                        + "and timeouts. Applies to the devices being captured.",
                    properties: ["url_pattern": Schema.string("The address, with * for any text."),
                                 "milliseconds": Schema.integer("How long to wait, up to 120000."),
                                 "method": Schema.string("Only this method. Default: any.")],
                    required: ["url_pattern", "milliseconds"]) { arguments in
                let rule = NetworkRule(method: try arguments.optionalString("method"), pattern: try arguments.string("url_pattern"),
                                       action: .delay(milliseconds: min(max(try arguments.int("milliseconds"), 0), 120_000)))
                await network.addRule(rule)
                return .text(await Self.ruleAdded(rule, network))
            },
            MCPTool(name: "network_map_local",
                    description: "Adds a rule that answers matching requests with a file on this Mac (read each time, typed by its extension): "
                        + "a captured response saved and edited, a fixture. Applies to the devices being captured.",
                    properties: ["url_pattern": Schema.string("The address, with * for any text."),
                                 "path": Schema.string("An absolute path on this Mac."),
                                 "status": Schema.integer("The status code. Default 200."),
                                 "method": Schema.string("Only this method. Default: any.")],
                    required: ["url_pattern", "path"]) { arguments in
                let path = try arguments.string("path")
                guard FileManager.default.fileExists(atPath: path) else { throw MCPToolError("There is no file at \(path).") }
                let rule = NetworkRule(method: try arguments.optionalString("method"), pattern: try arguments.string("url_pattern"),
                                       action: .mapLocal(path: path, status: try arguments.optionalInt("status") ?? 200))
                await network.addRule(rule)
                return .text(await Self.ruleAdded(rule, network))
            },
            MCPTool(name: "network_set_rule",
                    description: "Turns a rule on or off, by the id network_rules gives (a prefix is enough).",
                    properties: ["id": Schema.string("The rule's id."), "enabled": Schema.boolean("true to turn it on.")],
                    required: ["id", "enabled"]) { arguments in
                var rule = try await rule(matching: try arguments.string("id"))
                rule.isEnabled = try arguments.bool("enabled", default: true)
                await network.updateRule(rule)
                return .text("\(rule.title) is \(rule.isEnabled ? "on" : "off").")
            },
            MCPTool(name: "network_remove_rule",
                    description: "Removes a rule by its id (a prefix is enough), or every rule when no id is given.",
                    properties: ["id": Schema.string("The rule's id. Default: all of them.")]) { arguments in
                guard let id = try arguments.optionalString("id") else {
                    await network.removeAllRules()
                    return .text("Removed every rule.")
                }
                let rule = try await rule(matching: id)
                await network.removeRule(id: rule.id)
                return .text("Removed \(rule.title).")
            },
            MCPTool(name: "network_repeat",
                    description: "Sends a recorded request again, as it was or with changes (method, url, headers, body), from this Mac, and "
                        + "gives the response; it is added to the list too. To try a request with a different body, a missing header, "
                        + "or after the server was fixed.",
                    properties: ["id": Schema.integer("The request's id from network_requests."),
                                 "method": Schema.string("Another method."),
                                 "url": Schema.string("Another address."),
                                 "headers": .object(["type": "object", "description": "Replaces the request's headers: {\"Name\": \"value\"}",
                                                     "additionalProperties": ["type": "string"]]),
                                 "body": Schema.string("Another body, as text."),
                                 "max_body_bytes": Schema.integer("Cut the response body at this size. Default 20000.")],
                    required: ["id"]) { arguments in
                let id = try arguments.int("id")
                guard let original = await network.capturedFlow(id: id) else { throw MCPToolError("No request has the id \(id).") }
                let headers = arguments.values["headers"]?.object.map { object in
                    object.sorted { $0.key < $1.key }.map { HTTPHeader($0.key, $0.value.string ?? $0.value.text) }
                }
                let flow = await network.repeatRequest(original, method: try arguments.optionalString("method"),
                                                       url: try arguments.optionalString("url"), headers: headers,
                                                       body: try arguments.optionalString("body").map { Data($0.utf8) })
                let limit = min(max(try arguments.optionalInt("max_body_bytes") ?? 20_000, 500), 500_000)
                return flow.state == .failed
                    ? .failure("The request failed: \(flow.error ?? "no answer")")
                    : .text(Self.clipped(Self.detail(flow, bodies: true, limit: limit), limit: 600_000))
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
            },
            MCPTool(name: "network_radios",
                    description: "Switches the Wi-Fi, mobile data, Bluetooth, NFC or airplane mode of an Android device (emulator or "
                        + "phone) on or off, to test an app without it, and says which radios are on afterwards. With no radio, only "
                        + "reports them. An emulator has no NFC; a simulator has none of these.",
                    properties: ["device": Schema.device,
                                 "radio": Schema.string("The radio to switch.", options: AndroidRadio.allCases.map(\.rawValue)),
                                 "enabled": Schema.boolean("true switches it on, false off. Required with radio.")]) { arguments in
                let device = try await device(arguments)
                guard await network.hasRadios(device) else { throw RadioError.notRunningAndroid(device.name) }
                var states: [AndroidRadio: Bool]
                if let name = try arguments.optionalString("radio") {
                    guard let radio = AndroidRadio(rawValue: name) else {
                        throw MCPToolError("Unknown radio “\(name)”. Use one of: " + AndroidRadio.allCases.map(\.rawValue).joined(separator: ", "))
                    }
                    guard try arguments.optionalBool("enabled") != nil else { throw MCPToolError("Say whether to switch \(radio.title) on: enabled true or false.") }
                    let enabled = try arguments.bool("enabled", default: true)
                    states = try await network.setRadio(radio, enabled: enabled, on: device)
                    if let now = states[radio], now != enabled {
                        throw MCPToolError("\(device.name) did not switch \(radio.title) \(enabled ? "on" : "off"): it is still \(now ? "on" : "off"). "
                                           + Self.radioLines(states))
                    }
                } else {
                    states = await network.radioStates(device)
                }
                return .text("\(device.name): " + Self.radioLines(states))
            },
            MCPTool(name: "network_repair",
                    description: "Brings back the internet of an Android emulator that lost it (often after the Mac slept: names no longer "
                        + "resolve) without restarting it. It looks a name up from inside the emulator and, when that fails, points its "
                        + "DNS at the Mac's again (images with the Play Store have no root, so they need a restart instead). Does "
                        + "nothing to a network that works, unless force is set: an emulator can have mobile data and no Wi-Fi (Wi-Fi "
                        + "\"not connected\", which a lookup does not show), and force switches its Wi-Fi off and on and says where the Wi-Fi ended.",
                    properties: ["device": Schema.device,
                                 "force": Schema.boolean("Repair even though the lookup works: switch the Wi-Fi off and on. Default false.")]) { arguments in
                let device = try await device(arguments)
                guard await network.slowsEmulator(device) else {
                    throw MCPToolError("\(device.name) is not an Android emulator: only those lose their network this way.")
                }
                let report = await network.repairEmulatorNetwork(device, force: try arguments.bool("force", default: false))
                if case .needsRestart = await network.emulatorIssues[device.id] { throw MCPToolError(report) }
                return .text(report)
            }
        ]
    }

    static func radioLines(_ states: [AndroidRadio: Bool]) -> String {
        let known = AndroidRadio.allCases.compactMap { radio in states[radio].map { "\(radio.title) \($0 ? "on" : "off")" } }
        return known.isEmpty ? "the device did not report its radios." : known.joined(separator: ", ") + "."
    }

    @MainActor
    func rule(matching id: String) throws -> NetworkRule {
        let found = network.rules.filter { $0.id.uuidString.lowercased().hasPrefix(id.lowercased()) }
        guard found.count == 1 else {
            throw MCPToolError(found.isEmpty ? "No rule has the id “\(id)”. network_rules lists them." : "“\(id)” matches several rules: use more of the id.")
        }
        return found[0]
    }

    @MainActor
    static func ruleAdded(_ rule: NetworkRule, _ network: NetworkViewModel) -> String {
        "Rule \(rule.id.uuidString.prefix(8)): \(rule.title)  →  \(rule.actionSummary)."
            + (network.isRunning ? "" : " It applies once a device is being captured (network_start).")
    }

    static func line(_ flow: HTTPFlow) -> String {
        var parts = ["#\(flow.id)", flow.method, flow.statusText, flow.urlString]
        if let duration = flow.duration { parts.append("\(Int(duration * 1000))ms") }
        if flow.responseBodySize > 0 { parts.append(ByteCountFormatter.string(fromByteCount: Int64(flow.responseBodySize), countStyle: .file)) }
        if !flow.kind.isEmpty { parts.append(flow.kind) }
        parts.append(flow.appName)
        if let rule = flow.ruleName { parts.append("rule: \(rule)") }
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
