import Darwin
import Foundation
import Testing
@testable import DeckhandCore

private func scratch() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/dh-share-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

// MARK: Shared folders

@Test func sharedFoldersListEachFolderUnderItsOwnName() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("a", to: root.appendingPathComponent("one/Downloads/a.txt"))
    try write("b", to: root.appendingPathComponent("two/Downloads/b.txt"))
    let folders = SharedFolders(folders: [root.appendingPathComponent("one/Downloads"), root.appendingPathComponent("two/Downloads"),
                                          root.appendingPathComponent("gone")])
    #expect(try folders.list("/").map(\.name) == ["Downloads", "Downloads 2"])
    #expect(try folders.list("/Downloads").map(\.name) == ["a.txt"])
    #expect(try folders.list("/Downloads 2").map(\.name) == ["b.txt"])
    #expect(SharedFolders(folders: []).isEmpty)
}

@Test func sharedFoldersListFoldersFirstAndSkipHiddenFiles() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    try write("1", to: root.appendingPathComponent("z.txt"))
    try write("2", to: root.appendingPathComponent(".secret"))
    try write("3", to: root.appendingPathComponent("sub/inner.png"))
    let folders = SharedFolders(folders: [root])
    let name = root.lastPathComponent
    let entries = try folders.list("/\(name)")
    #expect(entries.map(\.name) == ["sub", "z.txt"])
    #expect(entries[0].isDirectory && entries[0].type == "vnd.android.document/directory")
    #expect(entries[1].size == 1 && entries[1].type == "text/plain")
    #expect(try folders.stat("/\(name)/sub/inner.png").type == "image/png")
    #expect(try folders.stat("/\(name)").isDirectory)
}

@Test func sharedFoldersRefuseWhatIsOutsideThem() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = root.appendingPathComponent("shared")
    try write("inside", to: shared.appendingPathComponent("ok.txt"))
    try write("outside", to: root.appendingPathComponent("private.txt"))
    try FileManager.default.createSymbolicLink(at: shared.appendingPathComponent("link.txt"),
                                               withDestinationURL: root.appendingPathComponent("private.txt"))
    let folders = SharedFolders(folders: [shared])
    #expect(throws: SharedFolderError.self) { try folders.file("/shared/../private.txt") }
    #expect(throws: SharedFolderError.self) { try folders.file("/shared/link.txt") }
    #expect(throws: SharedFolderError.self) { try folders.list("/shared/..") }
    #expect(throws: SharedFolderError.self) { try folders.file("/other/ok.txt") }
    #expect(throws: SharedFolderError.self) { try folders.file("/shared") }
    #expect(try String(contentsOf: folders.file("/shared/ok.txt"), encoding: .utf8) == "inside")
}

// MARK: Bridge server

/// What the helper app does: connects to the socket, sends a line and bytes, and reads the answer.
private final class Client {
    let channel: SocketChannel
    let reader: ByteReader

    init(path: String) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: bytes.count) { pointer in
                for (index, byte) in bytes.enumerated() { pointer[index] = byte }
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(connected == 0)
        channel = SocketChannel(descriptor: descriptor)
        reader = ByteReader(channel)
    }

    deinit { channel.close() }

    @discardableResult
    func request(_ fields: [String: JSONValue], token: String = "secret", body: Data = Data()) throws -> JSONValue {
        var fields = fields
        fields["token"] = .string(token)
        var line = try JSONEncoder.sorted.encode(JSONValue.object(fields))
        line.append(0x0a)
        try channel.write(line + body)
        let reply = try #require(try reader.readLine())
        return try JSONDecoder().decode(JSONValue.self, from: reply)
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var shares: [(ReceivedShare, String)] = []
    func addText(_ text: String) { lock.withLock { texts.append(text) } }
    func addShare(_ share: ReceivedShare, _ id: String) { lock.withLock { shares.append((share, id)) } }
    var copied: [String] { lock.withLock { texts } }
    var all: [(ReceivedShare, String)] { lock.withLock { shares } }
}

private struct Bridge {
    let server: DeviceBridgeServer
    let received = Received()
    let saved: URL
    let shared: URL
    let path: String
    let root: URL

    init(namesDevice: Bool = false) throws {
        root = try scratch()
        saved = root.appendingPathComponent("Downloads")
        shared = root.appendingPathComponent("Shared")
        path = root.appendingPathComponent("b.sock").path
        let received = received
        let saved = saved
        let shared = shared
        server = DeviceBridgeServer(saveDirectory: { saved }, folders: { [shared] }, copyText: { received.addText($0) })
        server.onReceive = { received.addShare($0, $1) }
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try server.listen(path: path, deviceId: "Pixel", token: "secret", namesDevice: namesDevice)
    }

    func finish() {
        server.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

@Test func aTextSharedFromADeviceIsCopied() throws {
    let bridge = try Bridge()
    defer { bridge.finish() }
    let client = try Client(path: bridge.path)
    let text = "héllo\nwörld 🚢"
    let reply = try client.request(["op": .string("text"), "size": .int(text.utf8.count)], body: Data(text.utf8))
    #expect(reply["ok"]?.bool == true)
    #expect(bridge.received.copied == [text])
    #expect(bridge.received.all.first?.0 == .text(text) && bridge.received.all.first?.1 == "Pixel")
}

@Test func aFileSharedFromADeviceIsSavedUnderANameThatIsFree() throws {
    let bridge = try Bridge()
    defer { bridge.finish() }
    let client = try Client(path: bridge.path)
    let body = Data((0..<300_000).map { UInt8($0 % 251) })
    for _ in 0..<3 {
        let reply = try client.request(["op": .string("file"), "name": .string("photo.png"), "size": .int(body.count)], body: body)
        #expect(reply["ok"]?.bool == true)
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: bridge.saved.path).sorted()
    // nothing half written is left behind
    #expect(names == ["photo 2.png", "photo 3.png", "photo.png"])
    #expect(try Data(contentsOf: bridge.saved.appendingPathComponent("photo 3.png")) == body)
    #expect(bridge.received.all.count == 3)
}

@Test func aFileNameFromADeviceCannotLeaveTheFolder() throws {
    let bridge = try Bridge()
    defer { bridge.finish() }
    let client = try Client(path: bridge.path)
    try client.request(["op": .string("file"), "name": .string("../../.bashrc"), "size": .int(1)], body: Data("x".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: bridge.saved.path) == ["bashrc"])
    #expect(DeviceBridgeServer.safeName("") == "Shared file")
    #expect(DeviceBridgeServer.safeName("a/b\\c.txt") == "c.txt")
    #expect(DeviceBridgeServer.safeName("...") == "Shared file")
}

@Test func aRequestWithoutTheRightTokenIsRefused() throws {
    let bridge = try Bridge()
    defer { bridge.finish() }
    let client = try Client(path: bridge.path)
    let reply = try client.request(["op": .string("text"), "size": .int(2)], token: "wrong", body: Data("hi".utf8))
    #expect(reply["ok"]?.bool == false)
    #expect(bridge.received.copied.isEmpty)
}

@Test func aDeviceReadsTheSharedFolders() throws {
    let bridge = try Bridge()
    defer { bridge.finish() }
    try write("on the mac", to: bridge.shared.appendingPathComponent("notes/a.txt"))
    let client = try Client(path: bridge.path)
    let roots = try client.request(["op": .string("list"), "path": .string("/")])
    #expect(roots["entries"]?.array?.first?["name"]?.string == "Shared")
    let listing = try client.request(["op": .string("list"), "path": .string("/Shared/notes")])
    #expect(listing["entries"]?.array?.first?["size"]?.int == 10)
    let stat = try client.request(["op": .string("stat"), "path": .string("/Shared/notes/a.txt")])
    #expect(stat["entry"]?["type"]?.string == "text/plain")
    // the same connection serves the next request, and a file follows its answer as bytes
    let read = try client.request(["op": .string("read"), "path": .string("/Shared/notes/a.txt")])
    #expect(read["size"]?.int == 10)
    #expect(String(decoding: try client.reader.read(exactly: 10), as: UTF8.self) == "on the mac")
    let refused = try client.request(["op": .string("read"), "path": .string("/Shared/../x")])
    #expect(refused["ok"]?.bool == false)
}

// MARK: Keeping devices ready

private let sdk = AndroidSDK(root: "/sdk")
private let adbPath = "/sdk/platform-tools/adb"
private func pixel(_ state: DeviceState = .running) -> Device {
    Device(id: "Pixel_9", name: "Pixel 9", platform: .android, osVersion: "API 36", state: state, serial: "emulator-5554")
}

@MainActor
private func makeSharing(_ runner: MockShellRunner, devices: @escaping @MainActor () -> [Device], enabled: @escaping @Sendable () -> Bool = { true },
                         directory: URL, apk: String? = "/helper.apk") -> DeviceSharing {
    let server = DeviceBridgeServer(saveDirectory: { directory }, folders: { [] }, copyText: { _ in })
    return DeviceSharing(server: server, runner: runner, locateSDK: { sdk }, helperAPK: { apk }, devices: devices, isEnabled: enabled,
                         socketDirectory: directory.path, makeToken: { "tok" })
}

@MainActor
@Test func aRunningAndroidDeviceGetsTheHelperTheSocketAndTheToken() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    let sharing = makeSharing(runner, devices: { [pixel()] }, directory: directory)
    await sharing.sync()
    #expect(sharing.readyDeviceIds == ["Pixel_9"])
    let commands = runner.commands
    #expect(commands.contains("\(adbPath) -s emulator-5554 install -r -g /helper.apk"))
    let socket = sharing.socketPath(for: pixel())
    #expect(commands.contains("\(adbPath) -s emulator-5554 reverse localabstract:deckhand-bridge localfilesystem:\(socket)"))
    #expect(commands.contains { $0.contains("am broadcast -n com.deckhand.helper/.ConfigureReceiver") && $0.hasSuffix("--es token tok") })
    #expect(FileManager.default.fileExists(atPath: socket))
    sharing.stop()
    #expect(!FileManager.default.fileExists(atPath: socket))
}

@MainActor
@Test func theReverseIsPutBackWhenAdbLostIt() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    let sharing = makeSharing(runner, devices: { [pixel()] }, directory: directory)
    await sharing.sync()
    let socket = sharing.socketPath(for: pixel())
    let reverse = "\(adbPath) -s emulator-5554 reverse localabstract:deckhand-bridge localfilesystem:\(socket)"
    runner.responses["\(adbPath) -s emulator-5554 reverse --list"] = .success("host-19 localabstract:deckhand-bridge localfilesystem:\(socket)")
    await sharing.sync()
    #expect(runner.commands.filter { $0 == reverse }.count == 1)
    runner.responses["\(adbPath) -s emulator-5554 reverse --list"] = .success("")
    await sharing.sync()
    #expect(runner.commands.filter { $0 == reverse }.count == 2)
    // nothing is installed or configured a second time
    #expect(runner.commands.filter { $0.contains(" install ") }.count == 1)
    sharing.stop()
}

@MainActor
@Test func aDeviceThatWentAwayIsLetGo() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    var present = [pixel()]
    let sharing = makeSharing(runner, devices: { present }, directory: directory)
    await sharing.sync()
    #expect(sharing.readyDeviceIds == ["Pixel_9"])
    present = [pixel(.stopped)]
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: sharing.socketPath(for: pixel())))
}

@MainActor
@Test func turningSharingOffTakesTheReverseAway() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    nonisolated(unsafe) var enabled = true
    let sharing = makeSharing(runner, devices: { [pixel()] }, enabled: { enabled }, directory: directory)
    await sharing.sync()
    enabled = false
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(runner.commands.contains("\(adbPath) -s emulator-5554 reverse --remove localabstract:deckhand-bridge"))
}

@MainActor
@Test func aBuildWithoutTheHelperSaysSo() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    let sharing = makeSharing(runner, devices: { [pixel()] }, directory: directory, apk: nil)
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(sharing.error?.contains("no helper app") == true)
}

@MainActor
@Test func phonesThatAreNotUsableAreSkipped() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    let unauthorized = Device(id: "ABC", name: "Phone", platform: .android, osVersion: "API 35", state: .unavailable, serial: "ABC", isPhysical: true)
    let iPhone = Device(id: "0000-UDID", name: "iPhone", platform: .ios, osVersion: "iOS 27", state: .running, isPhysical: true)
    let sharing = makeSharing(runner, devices: { [unauthorized, iPhone] }, directory: directory)
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(runner.commands.isEmpty)
}

// MARK: iOS simulators

private func makeShareArchive(in directory: URL, content: String = "build 1") throws -> String {
    let app = directory.appendingPathComponent("src/DeckhandShare.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    try Data(content.utf8).write(to: app.appendingPathComponent("DeckhandShare"))
    let zip = directory.appendingPathComponent("DeckhandShareIOS.zip")
    try? FileManager.default.removeItem(at: zip)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    process.arguments = ["-c", "-k", "--keepParent", app.path, zip.path]
    try process.run()
    process.waitUntilExit()
    return zip.path
}

private let iPhone17 = Device(id: "1EB2", name: "iPhone 17", platform: .ios, osVersion: "iOS 27", state: .running)

@MainActor
private func makeSimulatorSharing(_ runner: MockShellRunner, directory: URL, archive: String?, devices: @escaping @MainActor () -> [Device] = { [iPhone17] },
                                  enabled: @escaping @Sendable () -> Bool = { true }) -> DeviceSharing {
    let server = DeviceBridgeServer(saveDirectory: { directory }, folders: { [] }, copyText: { _ in })
    let app = IOSShareApp(runner: runner, bundled: { archive }, supportDirectory: directory.appendingPathComponent("ios").path)
    return DeviceSharing(server: server, runner: runner, locateSDK: { nil }, helperAPK: { nil }, devices: devices, isEnabled: enabled,
                         socketDirectory: directory.path, makeToken: { "tok" }, iosApp: app,
                         configPath: directory.appendingPathComponent("config/ios.json").path)
}

@MainActor
@Test func aRunningSimulatorGetsTheShareAppAndTheFileThatSaysWhereDeckhandIs() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    // not on the simulator yet
    runner.responses["/usr/bin/xcrun simctl get_app_container 1EB2 com.deckhand.share"] = .failure(ShellError(command: "simctl", exitCode: 2, stderr: "No such file"))
    let sharing = makeSimulatorSharing(runner, directory: directory, archive: try makeShareArchive(in: directory))
    await sharing.sync()
    #expect(sharing.readyDeviceIds == ["1EB2"])
    #expect(sharing.error == nil)
    let installs = runner.commands.filter { $0.hasPrefix("/usr/bin/xcrun simctl install 1EB2 ") }
    #expect(installs.count == 1 && installs[0].hasSuffix("/DeckhandShare.app"))
    #expect(runner.commands.contains("/usr/bin/xcrun simctl launch 1EB2 com.deckhand.share --register"))
    let config = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config/ios.json"))) as? [String: String]
    #expect(config?["token"] == "tok" && config?["socket"] == sharing.simulatorSocketPath())
    #expect(FileManager.default.fileExists(atPath: sharing.simulatorSocketPath()))
    sharing.stop()
    #expect(!FileManager.default.fileExists(atPath: sharing.simulatorSocketPath()))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("config/ios.json").path))
}

@MainActor
@Test func theShareAppIsInstalledAgainOnlyWhenItChangedOrWentMissing() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    let archive = try makeShareArchive(in: directory)
    let app = IOSShareApp(runner: runner, bundled: { archive }, supportDirectory: directory.appendingPathComponent("ios").path)
    try await app.install(on: "1EB2")
    try await app.install(on: "1EB2")
    #expect(runner.commands.filter { $0.contains("simctl install") }.count == 1)
    // another build
    let newer = try makeShareArchive(in: directory, content: "build 2")
    let upgraded = IOSShareApp(runner: runner, bundled: { newer }, supportDirectory: directory.appendingPathComponent("ios").path)
    try await upgraded.install(on: "1EB2")
    #expect(runner.commands.filter { $0.contains("simctl install") }.count == 2)
    // an erased simulator
    runner.responses["/usr/bin/xcrun simctl get_app_container 1EB2 com.deckhand.share"] = .failure(ShellError(command: "simctl", exitCode: 2, stderr: ""))
    try await upgraded.install(on: "1EB2")
    #expect(runner.commands.filter { $0.contains("simctl install") }.count == 3)
}

@MainActor
@Test func aBuildWithoutTheShareAppSaysSo() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let sharing = makeSimulatorSharing(MockShellRunner(), directory: directory, archive: nil)
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(sharing.error?.contains("no share app for iOS simulators") == true)
}

@MainActor
@Test func theSimulatorSocketGoesWhenTheLastSimulatorDoes() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let runner = MockShellRunner()
    nonisolated(unsafe) var present = [iPhone17]
    let sharing = makeSimulatorSharing(runner, directory: directory, archive: try makeShareArchive(in: directory), devices: { present })
    await sharing.sync()
    #expect(FileManager.default.fileExists(atPath: sharing.simulatorSocketPath()))
    present = []
    await sharing.sync()
    #expect(sharing.readyDeviceIds.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: sharing.simulatorSocketPath()))
}

@Test func theSocketOfAllSimulatorsNamesTheSimulatorOfEachRequest() throws {
    let bridge = try Bridge(namesDevice: true)
    defer { bridge.finish() }
    let client = try Client(path: bridge.path)
    try client.request(["op": .string("text"), "size": .int(2), "device": .string("1EB2")], body: Data("hi".utf8))
    #expect(bridge.received.all.first?.1 == "1EB2")
}
