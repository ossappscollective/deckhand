import Foundation

extension DeckhandMCP {
    func appDataTools() -> [MCPTool] {
        let app = Schema.string("The app: bundle id on iOS (com.example.app), package name on Android.")
        let path = Schema.string("A path inside the app's storage, without a leading slash (Documents/notes on iOS, files/notes on Android).")
        let database = Schema.string("The path of the database inside the app's storage, as app_databases lists it.")
        let source = Schema.string("Android: the preferences file (as app_preferences shows it). Without it, the first one.")
        return [
            MCPTool(name: "app_files",
                    description: "Lists a folder of an app's own storage: its sandbox on an iOS simulator, or its private folder on an "
                        + "Android app that is a debug build. Without a path, the top of it.",
                    properties: ["device": Schema.device, "app": app, "path": path], required: ["app"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let folder = try arguments.optionalString("path") ?? ""
                let entries = try await run { try await appData.list(folder, of: name, on: device) }
                let lines = entries.map { entry in
                    entry.isDirectory ? "\(entry.path)/" : "\(entry.path)  \(entry.size.map { "\($0) bytes" } ?? "")"
                }
                return .text(Self.clipped("\(entries.count) entries in \(folder.isEmpty ? "/" : folder)\n" + lines.joined(separator: "\n")))
            },
            MCPTool(name: "app_file_read",
                    description: "Reads a file of an app's own storage: its text, or for a binary file its size and the first bytes in hex. "
                        + "Property lists are not decoded here: use app_preferences. Reads at most `max_bytes`.",
                    properties: ["device": Schema.device, "app": app, "path": path,
                                 "max_bytes": Schema.integer("Default 20000, at most 200000.")],
                    required: ["app", "path"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let file = try arguments.string("path")
                let limit = min(max(try arguments.optionalInt("max_bytes") ?? 20_000, 1), 200_000)
                let data = try await run { try await appData.read(file, of: name, on: device, limit: limit + 1) }
                let more = data.count > limit
                let shown = data.prefix(limit)
                let text = String(data: shown, encoding: .utf8)
                let body = text ?? "binary, first bytes in hex:\n" + shown.prefix(256).map { String(format: "%02x", $0) }.joined(separator: " ")
                return .text(Self.clipped(body + (more ? "\n… more than \(limit) bytes, cut" : "")))
            },
            MCPTool(name: "app_file_save",
                    description: "Copies a file or folder of an app's own storage to a path on this Mac, which must not exist yet.",
                    properties: ["device": Schema.device, "app": app, "path": path,
                                 "destination": Schema.string("An absolute path on this Mac for the copy (a file's new name, or the new folder).")],
                    required: ["app", "path", "destination"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let file = try arguments.string("path")
                let destination = try arguments.string("destination")
                guard destination.hasPrefix("/") else { throw MCPToolError("destination is an absolute path.") }
                try await run { try await appData.pull(file, of: name, on: device, to: URL(fileURLWithPath: destination)) }
                return .text("Saved \(file) to \(destination).")
            },
            MCPTool(name: "app_file_upload",
                    description: "Copies a file or folder of this Mac into a folder of an app's own storage, replacing what has the same name. "
                        + "A running app may have the old one open: stop_app first.",
                    properties: ["device": Schema.device, "app": app, "source": Schema.string("An absolute path on this Mac."),
                                 "folder": Schema.string("The folder of the app to put it in. Default: the top of the storage.")],
                    required: ["app", "source"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let source = try arguments.string("source")
                let folder = try arguments.optionalString("folder") ?? ""
                guard source.hasPrefix("/") else { throw MCPToolError("source is an absolute path.") }
                try await run { try await appData.push(URL(fileURLWithPath: source), into: folder, of: name, on: device) }
                return .text("Copied \((source as NSString).lastPathComponent) into \(folder.isEmpty ? "/" : folder).")
            },
            MCPTool(name: "app_file_delete", description: "Deletes a file or a folder with everything in it from an app's own storage.",
                    properties: ["device": Schema.device, "app": app, "path": path], required: ["app", "path"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let file = try arguments.string("path")
                try await run { try await appData.delete(file, of: name, on: device) }
                return .text("Deleted \(file).")
            },
            MCPTool(name: "app_preferences",
                    description: "Lists the preferences an app keeps: its UserDefaults on an iOS simulator, its SharedPreferences on a debuggable "
                        + "Android app. Each has a key, a type and its value.",
                    properties: ["device": Schema.device, "app": app,
                                 "query": Schema.string("Only keys or values that contain this.")],
                    required: ["app"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                var all = try await run { try await appData.preferences(of: name, on: device) }
                if let query = try arguments.optionalString("query"), !query.isEmpty {
                    all = all.filter { $0.key.localizedCaseInsensitiveContains(query) || $0.value.localizedCaseInsensitiveContains(query) }
                }
                let lines = all.map { "\($0.source.map { "\($0): " } ?? "")\($0.key) (\($0.kind.rawValue)) = \(Self.shortened($0.value))" }
                return .text(Self.clipped("\(all.count) preferences\n" + lines.joined(separator: "\n")))
            },
            MCPTool(name: "set_app_preference",
                    description: "Changes a preference of an app: a string, whole number, number or bool. On iOS the app is quit first (it keeps "
                        + "its preferences in memory and would write them back) and reads the new value when it starts. On Android the "
                        + "app reads the file again when it starts: stop_app, then launch_app.",
                    properties: ["device": Schema.device, "app": app, "key": Schema.string("The key."),
                                 "value": Schema.string("The new value as text: true or false for a bool."),
                                 "type": Schema.string("string, int, float or bool.", options: ["string", "int", "float", "bool"]),
                                 "source": source],
                    required: ["app", "key", "value", "type"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let key = try arguments.string("key")
                let value = try arguments.string("value")
                guard let kind = AppPreference.Kind(rawValue: try arguments.string("type")) else {
                    throw MCPToolError("type is string, int, float or bool.")
                }
                let file = try arguments.optionalString("source")
                try await run { try await appData.setPreference(key, to: value, kind: kind, source: file, of: name, on: device) }
                return .text("Set \(key) to \(value) in \(name).")
            },
            MCPTool(name: "delete_app_preference", description: "Removes a preference of an app. See set_app_preference for when the app sees it.",
                    properties: ["device": Schema.device, "app": app, "key": Schema.string("The key."), "source": source],
                    required: ["app", "key"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let key = try arguments.string("key")
                let file = try arguments.optionalString("source")
                try await run { try await appData.deletePreference(key, source: file, of: name, on: device) }
                return .text("Removed \(key) from \(name).")
            },
            MCPTool(name: "app_databases",
                    description: "Lists the SQLite databases (.db, .sqlite, .sqlite3) of an app's own storage.",
                    properties: ["device": Schema.device, "app": app], required: ["app"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let found = try await run { try await appData.databases(of: name, on: device) }
                let lines = found.map { "\($0.path)  \($0.size.map { "\($0) bytes" } ?? "")" }
                return .text("\(found.count) databases\n" + lines.joined(separator: "\n"))
            },
            MCPTool(name: "query_app_database",
                    description: "Runs a read-only SQL query on a database of an app and gives the rows as a table. A SELECT is cut at `limit` rows. "
                        + "Use `.tables`-like queries on sqlite_master to find the tables: SELECT name, sql FROM sqlite_master. An Android "
                        + "database is read from a copy of its files, so what the app has not written yet is not in it.",
                    properties: ["device": Schema.device, "app": app, "database": database,
                                 "sql": Schema.string("One SQL statement."),
                                 "limit": Schema.integer("Rows to keep. Default 100, at most 1000.")],
                    required: ["app", "database", "sql"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let file = try arguments.string("database")
                let sql = try arguments.string("sql")
                let limit = min(max(try arguments.optionalInt("limit") ?? 100, 1), 1000)
                let result = try await run { try await appData.query(sql, database: file, of: name, on: device, limit: limit) }
                return .text(Self.clipped(Self.table(result)))
            },
            MCPTool(name: "execute_app_database",
                    description: "Runs SQL that changes a database of an app (INSERT, UPDATE, DELETE, CREATE…). iOS simulators only. Quit the app "
                        + "first (stop_app) if it has the database open.",
                    properties: ["device": Schema.device, "app": app, "database": database, "sql": Schema.string("One SQL statement.")],
                    required: ["app", "database", "sql"], destructive: true) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("app")
                let file = try arguments.string("database")
                let sql = try arguments.string("sql")
                let result = try await run { try await appData.query(sql, database: file, of: name, on: device, allowWrites: true) }
                return .text(result.columns.isEmpty ? "Done." : Self.clipped(Self.table(result)))
            }
        ]
    }

    /// An error of the service reads as the tool's own.
    private func run<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch let error as AppDataError { throw MCPToolError(error.description) }
    }

    private static func shortened(_ text: String, limit: Int = 300) -> String {
        text.count > limit ? String(text.prefix(limit)) + "… (\(text.count) characters)" : text
    }

    static func table(_ result: DatabaseResult) -> String {
        guard !result.columns.isEmpty else { return "No rows." }
        let lines = [result.columns.joined(separator: " | ")] + result.rows.map { $0.map { shortened($0, limit: 200) }.joined(separator: " | ") }
        return lines.joined(separator: "\n") + "\n\(result.rows.count) rows" + (result.isTruncated ? " (more were left out)" : "")
    }
}
