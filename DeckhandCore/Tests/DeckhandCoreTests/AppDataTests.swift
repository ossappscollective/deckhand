import Foundation
import Testing
@testable import DeckhandCore

/// Answers `simctl get_app_container` with a folder of the test, and runs everything else (sqlite3) for real.
private struct ContainerRunner: ShellRunner {
    let container: String
    let real = ProcessShellRunner()

    func run(_ executable: String, _ arguments: [String]) async throws -> String {
        if arguments.first == "simctl" {
            return arguments.contains("get_app_container") ? container + "\n" : ""
        }
        return try await real.run(executable, arguments)
    }

    func launchDetached(_ executable: String, _ arguments: [String], failureWindow: Duration) async throws {}
}

private struct FileStreamer: ByteStreaming {
    let outputs: [String: String]

    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        let key = arguments.last ?? ""
        let match = outputs.first { key.contains($0.key) }?.value ?? ""
        return AsyncThrowingStream { continuation in
            continuation.yield(Data(match.utf8))
            continuation.finish()
        }
    }
}

@Suite("App data")
struct AppDataTests {
    private let simulator = Device(id: "UDID", name: "iPhone", platform: .ios, osVersion: "27", state: .running)
    private let phone = Device(id: "Pixel", name: "Pixel", platform: .android, osVersion: "35", state: .running, serial: "emulator-5554")
    private let adb = "/sdk/platform-tools/adb"

    private func container() throws -> String {
        let directory = NSTemporaryDirectory() + "dh-appdata-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory + "/Documents/notes", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: directory + "/Library/Preferences", withIntermediateDirectories: true)
        try "hello".write(toFile: directory + "/Documents/a.txt", atomically: true, encoding: .utf8)
        return directory
    }

    private func service(container: String) -> AppDataService {
        AppDataService(runner: ContainerRunner(container: container), locateSDK: { AndroidSDK(root: "/sdk") })
    }

    @Test func pathsCannotLeaveTheApp() throws {
        #expect(try AppDataService.relative("/Documents//a/./b") == "Documents/a/b")
        #expect(try AppDataService.relative("") == "")
        #expect(throws: AppDataError.self) { try AppDataService.relative("Documents/../../etc") }
        #expect(throws: AppDataError.self) { try AppDataService.relative("~/x") }
    }

    @Test func listsAndReadsASimulatorsFiles() async throws {
        let root = try container()
        let data = service(container: root)
        let top = try await data.list("Documents", of: "com.x", on: simulator)
        #expect(top.map(\.name) == ["notes", "a.txt"])
        #expect(top[0].isDirectory)
        #expect(top[1].size == 5)
        #expect(top[1].path == "Documents/a.txt")
        #expect(String(decoding: try await data.read("Documents/a.txt", of: "com.x", on: simulator), as: UTF8.self) == "hello")
        await #expect(throws: AppDataError.self) { try await data.read("../x", of: "com.x", on: simulator) }
    }

    @Test func parsesTheLongListingOfAnAndroidFolder() {
        let output = """
        total 16
        drwx------  2 u0_a232 u0_a232 4096 2026-11-26 10:56 shared_prefs
        -rw-------  1 u0_a232 u0_a232  343 2026-11-26 10:57 my file.xml
        lrwxrwxrwx  1 u0_a232 u0_a232   12 2026-11-26 10:57 link -> /x/y
        """
        let entries = AppDataService.parseLs(output, in: "files")
        #expect(entries.map(\.path) == ["files/shared_prefs", "files/my file.xml", "files/link"])
        #expect(entries[0].isDirectory)
        #expect(entries[1].size == 343)
        #expect(entries[1].modified != nil)
    }

    @Test func readsPreferencesOfASimulatorApp() async throws {
        let root = try container()
        let plist: [String: Any] = ["name": "Ann", "count": 3, "ratio": 1.5, "on": true, "blob": Data([1, 2]), "list": [1, 2]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: root + "/Library/Preferences/com.x.plist"))
        let preferences = try await service(container: root).preferences(of: "com.x", on: simulator)
        let byKey = Dictionary(uniqueKeysWithValues: preferences.map { ($0.key, $0) })
        #expect(byKey["name"]?.kind == .string)
        #expect(byKey["count"]?.kind == .int)
        #expect(byKey["ratio"]?.kind == .float)
        #expect(byKey["on"]?.kind == .bool)
        #expect(byKey["on"]?.value == "true")
        #expect(byKey["blob"]?.value == "2 bytes")
        #expect(byKey["list"]?.kind == .array)
        #expect(byKey["list"]?.isEditable == false)
    }

    @Test func changesAndDeletesASimulatorPreference() async throws {
        let root = try container()
        let file = root + "/Library/Preferences/com.x.plist"
        try PropertyListSerialization.data(fromPropertyList: ["name": "Ann", "count": 3], format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: file))
        let data = service(container: root)
        try await data.setPreference("count", to: "9", kind: .int, of: "com.x", on: simulator)
        try await data.setPreference("fresh", to: "yes", kind: .bool, of: "com.x", on: simulator)
        await #expect(throws: AppDataError.self) { try await data.setPreference("count", to: "nine", kind: .int, of: "com.x", on: simulator) }
        try await data.deletePreference("name", of: "com.x", on: simulator)
        let saved = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: file)), format: nil) as? [String: Any])
        #expect(saved["count"] as? Int == 9)
        #expect(saved["fresh"] as? Bool == true)
        #expect(saved["name"] == nil)
    }

    @Test func parsesAndWritesSharedPreferences() {
        let xml = """
        <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
        <map>
            <string name="user">Ann &amp; Bob</string>
            <int name="count" value="3" />
            <long name="seen" value="9999999999" />
            <boolean name="on" value="true" />
            <float name="ratio" value="1.5" />
            <set name="tags"><string>a</string><string>b</string></set>
        </map>
        """
        let entries = AppDataService.parseSharedPreferences(xml)
        #expect(entries.map(\.name) == ["user", "count", "seen", "on", "ratio", "tags"])
        #expect(entries[0].value == "Ann & Bob")
        #expect(entries[2].kind == .int)
        #expect(entries[3].kind == .bool)
        #expect(entries[5].items == ["a", "b"])
        #expect(AppDataService.parseSharedPreferences(AppDataService.serializeSharedPreferences(entries)) == entries)
    }

    @Test func readsAndChangesAndroidPreferences() async throws {
        let xml = "<map><string name=\"user\">Ann</string><long name=\"seen\" value=\"5\" /></map>"
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 shell run-as com.x ls shared_prefs"] = .success("a.xml\nnot-prefs.txt\n")
        let data = AppDataService(runner: runner, streamer: FileStreamer(outputs: ["shared_prefs/a.xml": xml]),
                                  locateSDK: { AndroidSDK(root: "/sdk") })
        let preferences = try await data.preferences(of: "com.x", on: phone)
        #expect(preferences.map(\.key) == ["user", "seen"])
        #expect(preferences[0].source == "a.xml")

        try await data.setPreference("seen", to: "6", kind: .int, source: "a.xml", of: "com.x", on: phone)
        let commands = runner.commands
        #expect(commands.contains { $0.contains("push") && $0.contains("/data/local/tmp/deckhand-prefs-") })
        #expect(commands.contains { $0.contains("run-as com.x sh -c") && $0.contains("> shared_prefs/a.xml") })
    }

    @Test func androidRefusesAnAppThatIsNotDebuggable() async {
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 shell run-as com.x ls -lA '.'"] = .failure(
            ShellError(command: "adb", exitCode: 1, stderr: "run-as: package not debuggable: com.x"))
        let data = AppDataService(runner: runner, locateSDK: { AndroidSDK(root: "/sdk") })
        await #expect(throws: AppDataError.notDebuggable("com.x")) { try await data.list("", of: "com.x", on: phone) }
    }

    @Test func parsesCSV() {
        let rows = CSV.parse("id,name\n1,\"a, b\"\n2,\"say \"\"hi\"\"\nthere\"\n3,NULL\n")
        #expect(rows == [["id", "name"], ["1", "a, b"], ["2", "say \"hi\"\nthere"], ["3", "NULL"]])
    }

    @Test func queriesASimulatorsDatabase() async throws {
        let root = try container()
        let file = root + "/Documents/db.sqlite"
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        setup.arguments = [file, "CREATE TABLE t(id INTEGER, name TEXT); INSERT INTO t VALUES (1,'a'),(2,NULL),(3,'c, d');"]
        try setup.run()
        setup.waitUntilExit()
        let data = service(container: root)

        let found = try await data.databases(of: "com.x", on: simulator)
        #expect(found.map(\.path) == ["Documents/db.sqlite"])

        let result = try await data.query("SELECT * FROM t ORDER BY id;", database: "Documents/db.sqlite", of: "com.x", on: simulator)
        #expect(result.columns == ["id", "name"])
        #expect(result.rows == [["1", "a"], ["2", "NULL"], ["3", "c, d"]])
        #expect(!result.isTruncated)

        let cut = try await data.query("SELECT * FROM t", database: "Documents/db.sqlite", of: "com.x", on: simulator, limit: 2)
        #expect(cut.rows.count == 2)
        #expect(cut.isTruncated)

        // read-only unless asked
        await #expect(throws: (any Error).self) {
            try await data.query("DELETE FROM t", database: "Documents/db.sqlite", of: "com.x", on: simulator)
        }
        _ = try await data.query("DELETE FROM t WHERE id = 1", database: "Documents/db.sqlite", of: "com.x", on: simulator, allowWrites: true)
        let left = try await data.query("SELECT count(*) AS n FROM t", database: "Documents/db.sqlite", of: "com.x", on: simulator)
        #expect(left.rows == [["2"]])
    }

    @Test func savesUploadsAndDeletesASimulatorsFiles() async throws {
        let root = try container()
        let data = service(container: root)
        let out = URL(fileURLWithPath: NSTemporaryDirectory() + "dh-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        try await data.pull("Documents/a.txt", of: "com.x", on: simulator, to: out.appendingPathComponent("copy.txt"))
        #expect(try String(contentsOf: out.appendingPathComponent("copy.txt"), encoding: .utf8) == "hello")
        await #expect(throws: AppDataError.self) {
            try await data.pull("Documents/a.txt", of: "com.x", on: simulator, to: out.appendingPathComponent("copy.txt"))
        }
        try await data.pull("Documents", of: "com.x", on: simulator, to: out.appendingPathComponent("folder"))
        #expect(FileManager.default.fileExists(atPath: out.path + "/folder/a.txt"))

        // a folder drags out as a zip, a file as itself
        let zip = try await data.export("Documents", isDirectory: true, of: "com.x", on: simulator)
        #expect(zip.lastPathComponent == "Documents.zip")
        #expect(FileManager.default.fileExists(atPath: zip.path))
        let plain = try await data.export("Documents/a.txt", isDirectory: false, of: "com.x", on: simulator)
        #expect(plain.lastPathComponent == "a.txt")

        try "new".write(to: out.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await data.push(out.appendingPathComponent("b.txt"), into: "Documents/sub", of: "com.x", on: simulator)
        #expect(try String(contentsOfFile: root + "/Documents/sub/b.txt", encoding: .utf8) == "new")
        try "newer".write(to: out.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await data.push(out.appendingPathComponent("b.txt"), into: "Documents/sub", of: "com.x", on: simulator)
        #expect(try String(contentsOfFile: root + "/Documents/sub/b.txt", encoding: .utf8) == "newer")

        try await data.delete("Documents/sub", of: "com.x", on: simulator)
        #expect(!FileManager.default.fileExists(atPath: root + "/Documents/sub"))
        await #expect(throws: AppDataError.self) { try await data.delete("", of: "com.x", on: simulator) }
        await #expect(throws: AppDataError.self) { try await data.delete("../x", of: "com.x", on: simulator) }
    }

    @Test func androidSavesUploadsAndDeletesThroughRunAs() async throws {
        let runner = MockShellRunner()
        let data = AppDataService(runner: runner, streamer: FileStreamer(outputs: ["cat 'files/a.bin'": "bytes"]),
                                  locateSDK: { AndroidSDK(root: "/sdk") })
        let out = URL(fileURLWithPath: NSTemporaryDirectory() + "dh-android-\(UUID().uuidString).bin")
        try await data.pull("files/a.bin", of: "com.x", on: phone, to: out)
        #expect(try String(contentsOf: out, encoding: .utf8) == "bytes")

        let local = URL(fileURLWithPath: NSTemporaryDirectory() + "up-\(UUID().uuidString).txt")
        try "x".write(to: local, atomically: true, encoding: .utf8)
        try await data.push(local, into: "files", of: "com.x", on: phone)
        try await data.delete("files/old dir", of: "com.x", on: phone)
        let commands = runner.commands
        #expect(commands.contains { $0.contains("push \(local.path) /data/local/tmp/deckhand-up-") })
        #expect(commands.contains { $0.contains("run-as com.x sh -c") && $0.contains("cp -R") && $0.contains("'files/\(local.lastPathComponent)'") })
        #expect(commands.contains("\(adb) -s emulator-5554 shell run-as com.x rm -rf 'files/old dir'"))
        #expect(commands.contains { $0.contains("shell rm -rf /data/local/tmp/deckhand-up-") })
    }
}
