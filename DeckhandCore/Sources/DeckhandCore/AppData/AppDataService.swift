import Foundation

/// Looks into the storage of an app on a device: its files, its preferences and its SQLite databases. A simulator's apps keep
/// theirs in plain folders of this Mac; an Android app's are reached with `run-as`, which only a debuggable build allows.
public struct AppDataService: Sendable {
    private let runner: any ShellRunner
    private let streamer: any ByteStreaming
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let temporaryDirectory: String
    private let sqlite = "/usr/bin/sqlite3"

    public init(runner: any ShellRunner = ProcessShellRunner(), streamer: any ByteStreaming = ProcessByteStreamer(),
                temporaryDirectory: String = NSTemporaryDirectory(), locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.streamer = streamer
        self.temporaryDirectory = temporaryDirectory
        self.locateSDK = locateSDK
    }

    /// The apps of a device that it makes sense to look into.
    public func installedApps(on device: Device, includeSystem: Bool = false) async throws -> [InstalledApp] {
        switch (device.platform, device.isPhysical) {
        case (.ios, true): return try await PhysicalIOSTools(runner: runner).listApps(device, includeSystem: includeSystem)
        case (.ios, false): return try await SimulatorTools(runner: runner).listApps(device, includeSystem: includeSystem)
        case (.android, _):
            guard let sdk = locateSDK() else { throw AppDataError.unsupported("Android SDK not found — set path in Settings") }
            return try await EmulatorTools(runner: runner, sdk: sdk).listApps(device, includeSystem: includeSystem)
        }
    }

    // MARK: Where things are

    /// A path inside the app's storage, as it is given: no way out of it.
    static func relative(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.contains(".."), !path.hasPrefix("~") else { throw AppDataError.outside(path) }
        return parts.filter { $0 != "." }.joined(separator: "/")
    }

    /// The folder of a simulator's app on this Mac.
    public func container(of app: String, on device: Device) async throws -> String {
        guard device.platform == .ios, !device.isPhysical else {
            throw AppDataError.unsupported("Only an iOS simulator's apps keep their files where this Mac can see them.")
        }
        let path = try await runner.run("/usr/bin/xcrun", ["simctl", "get_app_container", device.id, app, "data"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { throw AppDataError.failed("\(app) has no storage on \(device.name): is it installed?") }
        return path
    }

    private struct Android {
        let adb: String
        let serial: String
        let package: String
    }

    private func android(_ device: Device, _ app: String) throws -> Android {
        guard let sdk = locateSDK() else { throw AppDataError.unsupported("Android SDK not found — set path in Settings") }
        guard let serial = device.serial else { throw AppDataError.unsupported("\(device.name) is not running") }
        return Android(adb: sdk.adbPath, serial: serial, package: app)
    }

    /// Runs a command as the app. `run-as` refuses an app that is not debuggable.
    private func asApp(_ target: Android, _ command: String) async throws -> String {
        do {
            return try await runner.run(target.adb, ["-s", target.serial, "shell", "run-as \(target.package) \(command)"])
        } catch let error as ShellError {
            if AndroidInspector.notDebuggable(error.stderr) || error.stderr.contains("run-as:") && error.stderr.contains("debuggable") {
                throw AppDataError.notDebuggable(target.package)
            }
            throw error
        }
    }

    private func bytes(_ target: Android, _ command: String) async throws -> Data {
        let stream = streamer.stream(target.adb, ["-s", target.serial, "exec-out", "run-as \(target.package) \(command)"])
        return try await withDeadline(.seconds(60), "adb exec-out") {
            var data = Data()
            for try await chunk in stream { data.append(chunk) }
            return data
        }
    }

    // MARK: Files

    public func list(_ path: String, of app: String, on device: Device) async throws -> [AppDataEntry] {
        let relative = try Self.relative(path)
        if device.platform == .ios {
            let directory = try await container(of: app, on: device) + (relative.isEmpty ? "" : "/" + relative)
            let names = try FileManager.default.contentsOfDirectory(atPath: directory)
            return names.compactMap { name -> AppDataEntry? in
                let full = directory + "/" + name
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: full) else { return nil }
                let isDirectory = (attributes[.type] as? FileAttributeType) == .typeDirectory
                return AppDataEntry(path: relative.isEmpty ? name : relative + "/" + name, isDirectory: isDirectory,
                                    size: isDirectory ? nil : (attributes[.size] as? NSNumber)?.intValue,
                                    modified: attributes[.modificationDate] as? Date)
            }.sorted(by: Self.order)
        }
        let target = try android(device, app)
        let output = try await asApp(target, "ls -lA \(RemoteShell.quote(relative.isEmpty ? "." : relative))")
        return Self.parseLs(output, in: relative).sorted(by: Self.order)
    }

    /// Folders first, then by name.
    static func order(_ first: AppDataEntry, _ second: AppDataEntry) -> Bool {
        first.isDirectory != second.isDirectory ? first.isDirectory : first.name.localizedStandardCompare(second.name) == .orderedAscending
    }

    /// `drwx------ 3 u0_a232 u0_a232 4096 2026-11-26 10:56 name`: toybox's long listing.
    static func parseLs(_ output: String, in directory: String) -> [AppDataEntry] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return output.split(whereSeparator: \.isNewline).compactMap { line -> AppDataEntry? in
            let fields = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: true)
            guard fields.count == 8, let first = fields[0].first, "-dl".contains(first) else { return nil }
            var name = String(fields[7])
            if first == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            return AppDataEntry(path: directory.isEmpty ? name : directory + "/" + name, isDirectory: first == "d",
                                size: first == "d" ? nil : Int(fields[4]), modified: formatter.date(from: "\(fields[5]) \(fields[6])"))
        }
    }

    /// The first `limit` bytes of a file.
    public func read(_ path: String, of app: String, on device: Device, limit: Int = 1_000_000) async throws -> Data {
        let relative = try Self.relative(path)
        guard !relative.isEmpty else { throw AppDataError.outside(path) }
        if device.platform == .ios {
            let file = try await container(of: app, on: device) + "/" + relative
            guard let handle = FileHandle(forReadingAtPath: file) else { throw AppDataError.failed("Could not open \(relative)") }
            defer { try? handle.close() }
            return try handle.read(upToCount: limit) ?? Data()
        }
        let target = try android(device, app)
        _ = try await asApp(target, "id")
        return try await bytes(target, "head -c \(limit) \(RemoteShell.quote(relative))")
    }

    // MARK: Copying and deleting

    /// Copies a file or folder of the app to `destination` on this Mac, which must not exist yet.
    public func pull(_ path: String, of app: String, on device: Device, to destination: URL) async throws {
        let relative = try Self.relative(path)
        guard !relative.isEmpty else { throw AppDataError.outside(path) }
        let manager = FileManager.default
        guard !manager.fileExists(atPath: destination.path) else { throw AppDataError.failed("\(destination.path) already exists.") }
        if device.platform == .ios {
            let source = try await container(of: app, on: device) + "/" + relative
            guard manager.fileExists(atPath: source) else { throw AppDataError.failed("There is no \(relative).") }
            try manager.copyItem(atPath: source, toPath: destination.path)
            return
        }
        let target = try android(device, app)
        _ = try await asApp(target, "id")
        let quoted = RemoteShell.quote(relative)
        let isDirectory = (try? await asApp(target, "test -d \(quoted) && echo yes"))?.contains("yes") == true
        if !isDirectory {
            try await download(target, "cat \(quoted)", to: destination)
            return
        }
        // a folder comes as a tar, which this Mac unpacks
        let work = URL(fileURLWithPath: temporaryDirectory + "deckhand-pull-\(UUID().uuidString)")
        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }
        let archive = work.appendingPathComponent("folder.tar")
        let parent = (relative as NSString).deletingLastPathComponent
        let name = (relative as NSString).lastPathComponent
        try await download(target, "tar -cf - -C \(RemoteShell.quote(parent.isEmpty ? "." : parent)) \(RemoteShell.quote(name))", to: archive)
        let unpacked = work.appendingPathComponent("out")
        try manager.createDirectory(at: unpacked, withIntermediateDirectories: true)
        _ = try await runner.run("/usr/bin/tar", ["-xf", archive.path, "-C", unpacked.path])
        try manager.moveItem(at: unpacked.appendingPathComponent(name), to: destination)
    }

    private func download(_ target: Android, _ command: String, to file: URL) async throws {
        let stream = streamer.stream(target.adb, ["-s", target.serial, "exec-out", "run-as \(target.package) \(command)"])
        do {
            try await withDeadline(.seconds(900), "adb exec-out") {
                FileManager.default.createFile(atPath: file.path, contents: nil)
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                for try await chunk in stream { try handle.write(contentsOf: chunk) }
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// A copy the person can drag out: a file as it is, a folder as a zip, in a folder of its own that the caller removes.
    public func export(_ path: String, isDirectory: Bool, of app: String, on device: Device) async throws -> URL {
        let name = (try Self.relative(path) as NSString).lastPathComponent
        removeOldExports()
        let work = URL(fileURLWithPath: temporaryDirectory + "deckhand-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let copy = work.appendingPathComponent(name)
        try await pull(path, of: app, on: device, to: copy)
        guard isDirectory else { return copy }
        let zip = work.appendingPathComponent(name + ".zip")
        _ = try await runner.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", copy.path, zip.path])
        try? FileManager.default.removeItem(at: copy)
        return zip
    }

    /// The copies made for drags are left to the app that took them; the ones from before the last hour go.
    private func removeOldExports() {
        let manager = FileManager.default
        let cutoff = Date().addingTimeInterval(-3600)
        for name in (try? manager.contentsOfDirectory(atPath: temporaryDirectory)) ?? [] where name.hasPrefix("deckhand-export-") {
            let path = temporaryDirectory + name
            if let created = (try? manager.attributesOfItem(atPath: path))?[.creationDate] as? Date, created < cutoff {
                try? manager.removeItem(atPath: path)
            }
        }
    }

    /// Puts a file or folder of this Mac in a folder of the app, replacing what has its name.
    public func push(_ local: URL, into folder: String, of app: String, on device: Device) async throws {
        let directory = try Self.relative(folder)
        let name = local.lastPathComponent
        let relative = directory.isEmpty ? name : directory + "/" + name
        guard FileManager.default.fileExists(atPath: local.path) else { throw AppDataError.failed("\(local.path) does not exist.") }
        if device.platform == .ios {
            let root = try await container(of: app, on: device)
            let destination = root + "/" + relative
            try FileManager.default.createDirectory(atPath: (destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination) { try FileManager.default.removeItem(atPath: destination) }
            try FileManager.default.copyItem(atPath: local.path, toPath: destination)
            return
        }
        let target = try android(device, app)
        _ = try await asApp(target, "id")
        let staged = "/data/local/tmp/deckhand-up-\(UUID().uuidString)"
        _ = try await runner.run(target.adb, ["-s", target.serial, "shell", "mkdir", "-p", staged])
        do {
            _ = try await runner.run(target.adb, ["-s", target.serial, "push", local.path, staged + "/"])
            // adb makes the folders it pushes unreadable to other users, and the app is one
            _ = try await runner.run(target.adb, ["-s", target.serial, "shell", "chmod", "-R", "a+rX", staged])
            let script = "mkdir -p \"$(dirname \"$1\")\"; rm -rf \"$1\"; cp -R \"$2\" \"$1\""
            _ = try await asApp(target, "sh -c \(RemoteShell.quote(script)) sh \(RemoteShell.quote(relative)) \(RemoteShell.quote(staged + "/" + name))")
        } catch {
            _ = try? await runner.run(target.adb, ["-s", target.serial, "shell", "rm", "-rf", staged])
            throw error
        }
        _ = try? await runner.run(target.adb, ["-s", target.serial, "shell", "rm", "-rf", staged])
    }

    public func delete(_ path: String, of app: String, on device: Device) async throws {
        let relative = try Self.relative(path)
        guard !relative.isEmpty else { throw AppDataError.outside(path) }
        if device.platform == .ios {
            try FileManager.default.removeItem(atPath: try await container(of: app, on: device) + "/" + relative)
            return
        }
        _ = try await asApp(try android(device, app), "rm -rf \(RemoteShell.quote(relative))")
    }

    // MARK: Preferences

    public func preferences(of app: String, on device: Device) async throws -> [AppPreference] {
        if device.platform == .ios {
            let file = try await container(of: app, on: device) + "/Library/Preferences/\(app).plist"
            guard FileManager.default.fileExists(atPath: file) else { return [] }
            return try Self.parsePlist(Data(contentsOf: URL(fileURLWithPath: file)))
        }
        let target = try android(device, app)
        var all: [AppPreference] = []
        for file in try await sharedPreferencesFiles(target) {
            let data = try await bytes(target, "cat \(RemoteShell.quote("shared_prefs/" + file))")
            all += Self.parseSharedPreferences(String(decoding: data, as: UTF8.self)).map { entry in
                AppPreference(key: entry.name, kind: entry.kind, value: entry.display, source: file)
            }
        }
        return all
    }

    private func sharedPreferencesFiles(_ target: Android) async throws -> [String] {
        try await asApp(target, "ls shared_prefs").split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasSuffix(".xml") }.sorted()
    }

    static func parsePlist(_ data: Data) throws -> [AppPreference] {
        guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        return dictionary.map { key, value in
            let (kind, text) = describe(value)
            return AppPreference(key: key, kind: kind, value: text)
        }.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    private static func describe(_ value: Any) -> (AppPreference.Kind, String) {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return (.bool, number.boolValue ? "true" : "false") }
            return String(cString: number.objCType) == "d" || String(cString: number.objCType) == "f" ? (.float, number.stringValue) : (.int, number.stringValue)
        case let text as String: return (.string, text)
        case let date as Date: return (.date, ISO8601DateFormatter().string(from: date))
        case let data as Data: return (.data, "\(data.count) bytes")
        case let array as [Any]: return (.array, summary(of: array, count: array.count, noun: "items"))
        case let dictionary as [String: Any]: return (.dictionary, summary(of: dictionary, count: dictionary.count, noun: "keys"))
        default: return (.string, String(describing: value))
        }
    }

    private static func summary(of value: Any, count: Int, noun: String) -> String {
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           data.count <= 400 {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(count) \(noun)"
    }

    /// Changes one preference. An iOS app's preferences are a file of the simulator's container, which the app has in memory and
    /// writes back: it is stopped first, and reads the new value when it starts again. Android's `SharedPreferences` are a file
    /// too, and the app reads it again when it starts.
    public func setPreference(_ key: String, to value: String, kind: AppPreference.Kind, source: String? = nil, of app: String,
                              on device: Device) async throws {
        guard [.string, .int, .float, .bool].contains(kind) else { throw AppDataError.failed("A \(kind.rawValue) cannot be changed here.") }
        if device.platform == .ios {
            try await editPlist(of: app, on: device) { dictionary in
                switch kind {
                case .string: dictionary[key] = value
                case .int:
                    guard let number = Int(value) else { throw AppDataError.failed("“\(value)” is not a whole number.") }
                    dictionary[key] = number
                case .float:
                    guard let number = Double(value) else { throw AppDataError.failed("“\(value)” is not a number.") }
                    dictionary[key] = number
                case .bool:
                    guard let flag = Self.bool(value) else { throw AppDataError.failed("A bool is true or false.") }
                    dictionary[key] = flag
                default: break
                }
            }
            return
        }
        try await editSharedPreferences(source: source, of: app, on: device) { entries in
            let tag: String
            switch kind {
            case .string: tag = "string"
            case .int: tag = entries.first { $0.name == key }?.tag == "long" ? "long" : "int"
            case .float: tag = "float"
            default: tag = "boolean"
            }
            if kind == .int, Int(value) == nil { throw AppDataError.failed("“\(value)” is not a whole number.") }
            if kind == .float, Double(value) == nil { throw AppDataError.failed("“\(value)” is not a number.") }
            if kind == .bool, Self.bool(value) == nil { throw AppDataError.failed("A bool is true or false.") }
            let stored = kind == .bool ? (Self.bool(value)! ? "true" : "false") : value
            let entry = SharedPreference(name: key, tag: tag, value: stored, items: [])
            if let index = entries.firstIndex(where: { $0.name == key }) { entries[index] = entry } else { entries.append(entry) }
        }
    }

    public func deletePreference(_ key: String, source: String? = nil, of app: String, on device: Device) async throws {
        if device.platform == .ios {
            try await editPlist(of: app, on: device) { $0[key] = nil }
        } else {
            try await editSharedPreferences(source: source, of: app, on: device) { $0.removeAll { $0.name == key } }
        }
    }

    static func bool(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "yes", "1": true
        case "false", "no", "0": false
        default: nil
        }
    }

    private func editPlist(of app: String, on device: Device, _ change: (inout [String: Any]) throws -> Void) async throws {
        let file = try await container(of: app, on: device) + "/Library/Preferences/\(app).plist"
        // the app keeps its preferences in memory and writes them back: stopped, it cannot undo the change
        _ = try? await runner.run("/usr/bin/xcrun", ["simctl", "terminate", device.id, app])
        var format = PropertyListSerialization.PropertyListFormat.binary
        var dictionary: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file),
           let read = try PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any] {
            dictionary = read
        }
        try change(&dictionary)
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: format, options: 0).write(to: URL(fileURLWithPath: file))
    }

    // MARK: Android's SharedPreferences

    struct SharedPreference: Equatable {
        var name: String
        /// `string`, `int`, `long`, `float`, `boolean` or `set`.
        var tag: String
        var value: String
        var items: [String]

        var kind: AppPreference.Kind {
            switch tag {
            case "string": .string
            case "int", "long": .int
            case "float": .float
            case "boolean": .bool
            default: .set
            }
        }

        var display: String { tag == "set" ? items.joined(separator: ", ") : value }
    }

    static func parseSharedPreferences(_ xml: String) -> [SharedPreference] {
        let parser = SharedPreferencesParser()
        let xmlParser = XMLParser(data: Data(xml.utf8))
        xmlParser.delegate = parser
        xmlParser.parse()
        return parser.entries
    }

    static func serializeSharedPreferences(_ entries: [SharedPreference]) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        }
        var lines = ["<?xml version='1.0' encoding='utf-8' standalone='yes' ?>", "<map>"]
        for entry in entries {
            switch entry.tag {
            case "string": lines.append("    <string name=\"\(escape(entry.name))\">\(escape(entry.value))</string>")
            case "set":
                lines.append("    <set name=\"\(escape(entry.name))\">")
                lines += entry.items.map { "        <string>\(escape($0))</string>" }
                lines.append("    </set>")
            default: lines.append("    <\(entry.tag) name=\"\(escape(entry.name))\" value=\"\(escape(entry.value))\" />")
            }
        }
        lines.append("</map>")
        return lines.joined(separator: "\n") + "\n"
    }

    private func editSharedPreferences(source: String?, of app: String, on device: Device,
                                       _ change: (inout [SharedPreference]) throws -> Void) async throws {
        let target = try android(device, app)
        let files = try await sharedPreferencesFiles(target)
        guard let file = source ?? files.first, files.contains(file) || source == nil else {
            throw AppDataError.failed("\(app) has no preferences file called \(source ?? "").")
        }
        let path = "shared_prefs/\(file)"
        var entries = Self.parseSharedPreferences(String(decoding: try await bytes(target, "cat \(RemoteShell.quote(path))"), as: UTF8.self))
        try change(&entries)
        let local = temporaryDirectory + "deckhand-prefs-\(UUID().uuidString).xml"
        try Data(Self.serializeSharedPreferences(entries).utf8).write(to: URL(fileURLWithPath: local))
        defer { try? FileManager.default.removeItem(atPath: local) }
        let staged = "/data/local/tmp/deckhand-prefs-\(UUID().uuidString).xml"
        _ = try await runner.run(target.adb, ["-s", target.serial, "push", local, staged])
        defer { Task { _ = try? await runner.run(target.adb, ["-s", target.serial, "shell", "rm", "-f", staged]) } }
        _ = try await asApp(target, "sh -c \(RemoteShell.quote("cat \(staged) > \(path)"))")
    }

    // MARK: Databases

    private static func findDatabases(under root: String, extensions: Set<String>) -> [AppDataEntry] {
        var found: [AppDataEntry] = []
        guard let walker = FileManager.default.enumerator(atPath: root) else { return [] }
        while let relative = walker.nextObject() as? String {
            if walker.level > 6 { walker.skipDescendants() }
            guard extensions.contains((relative as NSString).pathExtension.lowercased()) else { continue }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root + "/" + relative, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            let attributes = try? FileManager.default.attributesOfItem(atPath: root + "/" + relative)
            found.append(AppDataEntry(path: relative, isDirectory: false, size: (attributes?[.size] as? NSNumber)?.intValue,
                                      modified: attributes?[.modificationDate] as? Date))
        }
        return found
    }

    public func databases(of app: String, on device: Device) async throws -> [AppDataEntry] {
        let extensions: Set<String> = ["db", "sqlite", "sqlite3", "db3"]
        if device.platform == .ios {
            let root = try await container(of: app, on: device)
            let found = Self.findDatabases(under: root, extensions: extensions)
            return found.sorted { $0.path < $1.path }
        }
        let target = try android(device, app)
        let output = try await asApp(target, "find . -maxdepth 5 -type f \\( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db3' \\)")
        return output.split(whereSeparator: \.isNewline).map { String($0).replacingOccurrences(of: "./", with: "", options: .anchored) }
            .sorted().map { AppDataEntry(path: $0, isDirectory: false) }
    }

    /// Runs SQL on one of the app's databases. A simulator's is opened where it is, and `allowWrites` lets the statement change it
    /// (stop the app first, or it may hold the database); an Android database is read from a copy of its files and cannot be
    /// changed. A query that gives rows is cut at `limit`.
    public func query(_ sql: String, database path: String, of app: String, on device: Device, limit: Int = 500,
                      allowWrites: Bool = false) async throws -> DatabaseResult {
        let relative = try Self.relative(path)
        var file: String
        var cleanup: String?
        if device.platform == .ios {
            file = try await container(of: app, on: device) + "/" + relative
        } else {
            guard !allowWrites else { throw AppDataError.unsupported("An Android database is read from a copy and cannot be changed from here.") }
            let target = try android(device, app)
            _ = try await asApp(target, "id")
            let directory = temporaryDirectory + "deckhand-db-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            file = directory + "/" + (relative as NSString).lastPathComponent
            cleanup = directory
            try await bytes(target, "cat \(RemoteShell.quote(relative))").write(to: URL(fileURLWithPath: file))
            // what the app has written and not yet folded into the file is in these
            for suffix in ["-wal", "-shm"] {
                if let extra = try? await bytes(target, "cat \(RemoteShell.quote(relative + suffix))"), !extra.isEmpty {
                    try extra.write(to: URL(fileURLWithPath: file + suffix))
                }
            }
        }
        defer { if let cleanup { try? FileManager.default.removeItem(atPath: cleanup) } }
        guard FileManager.default.fileExists(atPath: file) else { throw AppDataError.failed("There is no database at \(relative).") }

        var statement = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while statement.hasSuffix(";") { statement.removeLast() }
        let lowered = statement.lowercased()
        let givesRows = lowered.hasPrefix("select") || lowered.hasPrefix("with") || lowered.hasPrefix("pragma")
        if (lowered.hasPrefix("select") || lowered.hasPrefix("with")), !lowered.contains("limit"), !statement.contains(";") {
            statement = "SELECT * FROM (\(statement)) LIMIT \(limit + 1)"
        }
        var arguments = ["-csv", "-header", "-nullvalue", "NULL", "-cmd", ".timeout 2000"]
        if !allowWrites { arguments.insert("-readonly", at: 0) }
        let command = arguments + [file, statement]
        let output = try await withDeadline(.seconds(60), "sqlite3") { try await runner.run(sqlite, command) }
        guard givesRows || !output.isEmpty else { return DatabaseResult(columns: [], rows: []) }
        var rows = CSV.parse(output)
        guard !rows.isEmpty else { return DatabaseResult(columns: [], rows: []) }
        let columns = rows.removeFirst()
        let truncated = rows.count > limit
        return DatabaseResult(columns: columns, rows: Array(rows.prefix(limit)), isTruncated: truncated)
    }
}

private final class SharedPreferencesParser: NSObject, XMLParserDelegate {
    var entries: [AppDataService.SharedPreference] = []
    private var current: AppDataService.SharedPreference?
    private var text = ""
    private var inSet = false

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        text = ""
        switch name {
        case "string" where inSet: break
        case "set":
            inSet = true
            current = AppDataService.SharedPreference(name: attributes["name"] ?? "", tag: "set", value: "", items: [])
        case "string", "int", "long", "float", "boolean":
            current = AppDataService.SharedPreference(name: attributes["name"] ?? "", tag: name, value: attributes["value"] ?? "", items: [])
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "string" where inSet: current?.items.append(text)
        case "string":
            current?.value = text
            if let current { entries.append(current) }
            current = nil
        case "set":
            inSet = false
            if let current { entries.append(current) }
            current = nil
        case "int", "long", "float", "boolean":
            if let current { entries.append(current) }
            current = nil
        default: break
        }
    }
}
