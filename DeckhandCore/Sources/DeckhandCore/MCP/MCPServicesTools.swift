import Foundation

extension DeckhandMCP {
    func serviceTools() -> [MCPTool] {
        let app = Schema.string("The app: bundle id on iOS (com.example.app), package name on Android.")
        return [
            MCPTool(name: "current_app",
                    description: "The id of the app showing on the device (bundle id on iOS, package name on Android), or none when the home "
                        + "screen is. An iOS simulator needs Baguette to tell.",
                    properties: ["device": Schema.device], readOnly: true) { arguments in
                let device = try await device(arguments)
                let front = await services.foregroundApp(on: device)
                return .text(front ?? "No app is in front (the home screen, or Deckhand cannot tell on this device).")
            },
            MCPTool(name: "send_notification",
                    description: "Shows a notification on the device. iOS simulator: a push for `app` (which must have been allowed to show "
                        + "notifications: it asks for that itself, so open it and accept the prompt first), as Apple's servers would send it. Android: a "
                        + "notification of the system (it is not from any app).",
                    properties: ["device": Schema.device, "title": Schema.string("The title."), "body": Schema.string("The text."),
                                 "app": app, "badge": Schema.integer("iOS: the badge number."),
                                 "sound": Schema.boolean("iOS: play the default sound. Default true.")],
                    required: ["title", "body"]) { arguments in
                let device = try await device(arguments)
                let title = try arguments.string("title")
                let body = try arguments.string("body")
                let name = try arguments.optionalString("app")
                let badge = try arguments.optionalInt("badge")
                let sound = try arguments.bool("sound", default: true)
                try await run { try await services.sendNotification(title: title, body: body, app: name, badge: badge, sound: sound, on: device) }
                return .text("Sent “\(title)”.")
            },
            MCPTool(name: "app_permissions",
                    description: "Android: lists the runtime permissions an app asks for and whether it has each. iOS simulator: lists the "
                        + "services set_app_permission takes (the simulator cannot say which ones an app has).",
                    properties: ["device": Schema.device, "app": app], required: ["app"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                if device.platform == .ios {
                    return .text("Services: " + SimulatorPermission.allCases.map(\.rawValue).joined(separator: ", ") + ", all")
                }
                let found = try await run { try await services.androidPermissions(of: name, on: device) }
                let lines = found.map { "\($0.isGranted ? "granted " : "denied  ") \($0.name)" }
                return .text("\(found.count) runtime permissions\n" + lines.joined(separator: "\n"))
            },
            MCPTool(name: "set_app_permission",
                    description: "Grants, revokes or resets a permission of an app, with no prompt. iOS simulator: `permission` is a service "
                        + "of app_permissions (`all` too) and `action` grant, revoke or reset (the app is asked again at the next use; "
                        + "the app may be quit). Android: `permission` is a full name such as android.permission.CAMERA, and `action` "
                        + "grant or revoke.",
                    properties: ["device": Schema.device, "app": app, "permission": Schema.string("The service or the permission."),
                                 "action": Schema.string("grant, revoke or reset.", options: ["grant", "revoke", "reset"])],
                    required: ["app", "permission", "action"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let permission = try arguments.string("permission")
                guard let action = PermissionAction(rawValue: try arguments.string("action")) else {
                    throw MCPToolError("action is grant, revoke or reset.")
                }
                if device.platform == .ios {
                    guard let service = SimulatorPermission(rawValue: permission) else {
                        throw MCPToolError("Unknown service “\(permission)”: " + SimulatorPermission.allCases.map(\.rawValue).joined(separator: ", "))
                    }
                    try await run { try await services.setPermission(service, action, app: name, on: device) }
                } else {
                    guard action != .reset else { throw MCPToolError("Android has grant and revoke.") }
                    try await run { try await services.setAndroidPermission(permission, granted: action == .grant, app: name, on: device) }
                }
                let done = ["grant": "Granted", "revoke": "Revoked", "reset": "Reset"][action.rawValue] ?? "Changed"
                return .text("\(done) \(permission) for \(name).")
            },
            MCPTool(name: "set_app_language",
                    description: "Starts an app in another language to test a translation. iOS simulator: the app is quit and launched again "
                        + "with the language. Android 13 or later: the app's own language is changed and it redraws.",
                    properties: ["device": Schema.device, "app": app, "language": Schema.string("A language tag such as fr, de or pt-BR.")],
                    required: ["app", "language"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let language = try arguments.string("language")
                try await run { try await services.setLanguage(language, app: name, on: device) }
                return .text("\(name) is now in \(language).")
            },
            MCPTool(name: "set_battery",
                    description: "Android emulator: sets the battery level and whether it is charging, for low-battery and charging states.",
                    properties: ["device": Schema.device, "level": Schema.integer("0 to 100."), "charging": Schema.boolean("Plugged in or not.")]) { arguments in
                let device = try await device(arguments)
                let level = try arguments.optionalInt("level")
                let charging: Bool? = try arguments.optionalBool("charging")
                guard level != nil || charging != nil else { throw MCPToolError("Give a level or charging.") }
                try await run { try await services.setBattery(level: level, charging: charging, on: device) }
                return .text("Battery set.")
            },
            MCPTool(name: "emulator_sms",
                    description: "Android emulator: receives a text message from a number.",
                    properties: ["device": Schema.device, "from": Schema.string("The sender's number."), "text": Schema.string("The message.")],
                    required: ["from", "text"]) { arguments in
                let device = try await device(arguments)
                let from = try arguments.string("from")
                let text = try arguments.string("text")
                try await run { try await services.sendSMS(from: from, text: text, on: device) }
                return .text("Received a message from \(from).")
            },
            MCPTool(name: "emulator_call",
                    description: "Android emulator: an incoming call from a number, or ends it.",
                    properties: ["device": Schema.device, "from": Schema.string("The caller's number."),
                                 "action": Schema.string("ring (default) or end.", options: ["ring", "end"])],
                    required: ["from"]) { arguments in
                let device = try await device(arguments)
                let from = try arguments.string("from")
                let end = try arguments.optionalString("action") == "end"
                try await run { end ? try await services.endCall(from: from, on: device) : try await services.call(from: from, on: device) }
                return .text(end ? "Ended the call from \(from)." : "\(from) is calling.")
            },
            MCPTool(name: "biometric",
                    description: "Face ID or Touch ID. iOS simulator: `enroll` or `unenroll` the phone, then `match` or `no_match` answers an "
                        + "app's prompt. Android emulator: `match` touches the sensor with the first enrolled fingerprint.",
                    properties: ["device": Schema.device,
                                 "action": Schema.string("enroll, unenroll, match or no_match.", options: ["enroll", "unenroll", "match", "no_match"])],
                    required: ["action"]) { arguments in
                let device = try await device(arguments)
                let action = try arguments.string("action")
                if device.platform == .android {
                    guard action == "match" else { throw MCPToolError("An Android emulator takes match only.") }
                    try await run { try await services.touchFingerprint(on: device) }
                } else {
                    guard let biometric = Biometric(rawValue: action == "no_match" ? "noMatch" : action) else {
                        throw MCPToolError("action is enroll, unenroll, match or no_match.")
                    }
                    try await run { try await services.biometric(biometric, on: device) }
                }
                return .text("Done: \(action).")
            }
        ]
    }

    private func run<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch let error as DeviceServicesError { throw MCPToolError(error.description) }
    }
}

extension DeviceServicesError: CustomStringConvertible {
    public var description: String { errorDescription ?? "" }
}
