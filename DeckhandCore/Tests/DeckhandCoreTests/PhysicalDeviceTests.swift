import Foundation
import Testing
@testable import DeckhandCore

private let adbDevices = """
List of devices attached
1cba1468               device usb:1048576X product:HLTE556N model:HLTE_556N device:HLTE556N transport_id:13
emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:11
R5CT1234               unauthorized usb:1 transport_id:4
192.168.1.5:5555       offline transport_id:5

"""

@Test func parsesPhysicalAndroidDevicesAndSkipsEmulators() {
    let devices = AvdParser.parsePhysicalDevices(adbDevices)
    #expect(devices.map(\.serial) == ["1cba1468", "R5CT1234", "192.168.1.5:5555"])
    #expect(devices.map(\.state) == ["device", "unauthorized", "offline"])
    #expect(devices.first?.model == "HLTE 556N")
    #expect(devices[1].model == nil)
}

@Test func listsAndroidPhysicalDevicesWithStates() async throws {
    let runner = MockShellRunner()
    runner.responses["/sdk/platform-tools/adb devices -l"] = .success(adbDevices)
    runner.responses["/sdk/platform-tools/adb -s 1cba1468 shell getprop ro.build.version.release"] = .success("14\r\n")
    let devices = try await PhysicalDeviceService(runner: runner).listAndroid(sdk: AndroidSDK(root: "/sdk"))
    #expect(devices.map(\.id) == ["1cba1468", "R5CT1234", "192.168.1.5:5555"])
    #expect(devices.map(\.state) == [.running, .unavailable, .unavailable])
    #expect(devices[0].osVersion == "Android 14")
    #expect(devices[0].isPhysical)
    #expect(devices[1].statusNote?.contains("USB debugging") == true)
    #expect(!runner.commands.contains { $0.contains("emulator-5554") })
}

@Test func aPhoneOnUsbAndOnWifiIsListedOnEachWithItsOwnSerial() async throws {
    let runner = MockShellRunner()
    runner.responses["/sdk/platform-tools/adb devices -l"] = .success("""
    List of devices attached
    B651C2B2GEEA           device usb:1 product:HiBreak model:HiBreak transport_id:4
    192.168.1.5:5555       device product:HiBreak model:HiBreak transport_id:3
    """)
    let devices = try await PhysicalDeviceService(runner: runner).listAndroid(sdk: AndroidSDK(root: "/sdk"))
    #expect(devices.map(\.id) == ["B651C2B2GEEA", "192.168.1.5:5555"])
    #expect(devices.map(\.isWireless) == [false, true])
}

@Test func baguetteListingAnAndroidPhoneDoesNotMakeItAnIPhone() {
    let output = """
    {"udid":"00008101-001419A42EA0001E","name":"iPhone de Lyynk","state":"unavailable","reality":"physical","model":"iPhone 12"}
    {"udid":"B651C2B2GEEA006000138","name":"HiBreak","state":"ready","reality":"physical","model":"HiBreak"}
    {"udid":"192.168.1.89:5555","name":"HiBreak","state":"ready","reality":"physical","model":"HiBreak"}
    {"udid":"Medium_Phone_2","name":"Medium_Phone_2","state":"off","reality":"emulated","model":"Medium_Phone_2"}
    """
    let devices = DeviceCtlParser.parseBaguetteDevices(output)
    #expect(devices.map(\.name).contains("iPhone de Lyynk"))
    #expect(!devices.map(\.id).contains("192.168.1.89:5555"))
}

private let devicectlJSON = """
{"result":{"devices":[
{"identifier":"SIM-1","properties":{"hardware":{"reality":"simulated","udid":"SIM-1","platform":"iOS","marketingName":"iPhone 17"},"state":{"name":"iPhone 17"}}},
{"identifier":"CORE-1","properties":{
 "connection":{"pairingState":"paired","state":"connected"},
 "hardware":{"reality":"physical","udid":"0000-UDID","platform":"iOS","marketingName":"iPhone 12"},
 "software":{"osVersionNumber":{"stringValue":"27.0.1"}},
 "state":{"name":"My iPhone"}}},
{"identifier":"CORE-2","properties":{
 "connection":{"pairingState":"unpaired"},
 "hardware":{"reality":"physical","udid":"0000-OTHER","platform":"iOS","marketingName":"iPad"},
 "state":{"name":"Old iPad"}}},
{"identifier":"CORE-3","properties":{
 "connection":{"pairingState":"paired","state":"unavailable"},
 "hardware":{"reality":"physical","udid":"0000-ASLEEP","platform":"iOS","marketingName":"iPhone 12"},
 "state":{"name":"Locked iPhone"}}},
{"identifier":"WATCH","properties":{"hardware":{"reality":"physical","udid":"W","platform":"watchOS"},"state":{"name":"Watch"}}}
]}}
"""

@Test func parsesPhysicalIOSDevicesOnly() throws {
    let devices = try DeviceCtlParser.parseDevices(json: devicectlJSON)
    #expect(devices.map(\.name) == ["Locked iPhone", "My iPhone", "Old iPad"])
    #expect(devices[1].id == "0000-UDID")
    #expect(devices[1].osVersion == "iOS 27.0.1")
    #expect(devices.map(\.state) == [.unavailable, .running, .unavailable])
    #expect(devices[0].statusNote?.contains("unlock the phone") == true)
    #expect(devices.allSatisfy { $0.isPhysical })
}

@Test func parsesAPhoneThatXcode273CallsFidelityNotReality() throws {
    let json = """
    {"result":{"devices":[
    {"identifier":"SIM-1","properties":{"hardware":{"fidelity":"simulated","udid":"SIM-1","platform":"iOS"},"state":{"name":"iPhone 17"}}},
    {"identifier":"CORE-1","properties":{
     "connection":{"pairingState":"paired","state":"connected"},
     "hardware":{"fidelity":"physical","udid":"00008150-UDID","platform":"iOS","marketingName":"iPhone 17"},
     "state":{"name":"iPhone de Valentin"}}}
    ]}}
    """
    let devices = try DeviceCtlParser.parseDevices(json: json)
    #expect(devices.map(\.name) == ["iPhone de Valentin"])
    #expect(devices.first?.state == .running)
}

@Test func parsesDeviceAppList() throws {
    let json = """
    {"result":{"apps":[
     {"bundleIdentifier":"com.b","name":"Beta","defaultApp":false},
     {"bundleIdentifier":"com.apple.mobilesafari","name":"Safari","defaultApp":true},
     {"bundleIdentifier":"com.a","name":"alpha"}]}}
    """
    let apps = try DeviceCtlParser.parseApps(json: json)
    #expect(apps.map(\.id) == ["com.a", "com.b", "com.apple.mobilesafari"])
    #expect(apps.map(\.isSystem) == [false, false, true])
}

private let phone = Device(id: "0000-UDID", name: "My iPhone", platform: .ios, osVersion: "iOS 27", state: .running,
                           isPhysical: true)
private let noNamer = CaptureNamer(now: { Date(timeIntervalSince1970: 0) }, prepareDirectory: { _ in })

@Test func physicalIOSToolsUseDevicectl() async throws {
    let runner = MockShellRunner()
    let tools = PhysicalIOSTools(runner: runner, namer: noNamer, temporaryDirectory: "/tmp")
    let shot = try await tools.screenshot(phone, directory: "/out")
    try await tools.launch(phone, app: "com.example")
    try await tools.uninstall(phone, app: "com.example")
    try await tools.install(phone, source: "/tmp/build.ipa")
    try await tools.stopRecording(phone)
    #expect(runner.commands == [
        "/usr/bin/xcrun devicectl device capture screenshot --device 0000-UDID --destination \(shot)",
        "/usr/bin/xcrun devicectl device process launch --device 0000-UDID --terminate-existing com.example",
        "/usr/bin/xcrun devicectl device uninstall app --device 0000-UDID com.example",
        "/usr/bin/xcrun devicectl device install app --device 0000-UDID /tmp/build.ipa",
        "/usr/bin/pkill -INT -f capture screen-record --device 0000-UDID"])
}

@Test func physicalDevicesLackEmulatorOnlyTools() {
    let android = Device(id: "S", name: "Phone", platform: .android, osVersion: "Android 14", state: .running,
                         serial: "S", isPhysical: true)
    #expect(!DeviceTool.location(latitude: 0, longitude: 0).isSupported(for: android))
    #expect(DeviceTool.rotate.isSupported(for: android))
    #expect(DeviceTool.screenshot.isSupported(for: android))
    #expect(DeviceTool.install("x").isSupported(for: android))
    #expect(!DeviceTool.animations(enabled: true).isSupported(for: phone))
    #expect(!DeviceTool.showTaps(enabled: true).isSupported(for: phone))
    #expect(!DeviceTool.shell.isSupported(for: phone))
    // devicectl answers a turn with success and the phone stays as its sensors hold it: a phone is turned by hand
    #expect(!DeviceTool.rotate.isSupported(for: phone))
    #expect(!DeviceTool.rotateLeft.isSupported(for: phone))
    // not every iPhone can simulate its status bar
    #expect(!DeviceTool.statusBar(clean: true).isSupported(for: phone))
    #expect(DeviceTool.launch(app: "x").isSupported(for: phone))
}

@Test func anIPhoneTakesWhatDevicectlCanDo() {
    for tool in [DeviceTool.appearance(dark: true), .openURL("x"), .location(latitude: 0, longitude: 0), .clearLocation,
                 .stopApp(app: "x"), .reboot, .screenshot, .install("x")] {
        #expect(tool.isSupported(for: phone), "\(tool)")
    }
}

@Test func physicalIOSCommandsAreDevicectlCommands() async throws {
    let runner = MockShellRunner()
    let tools = PhysicalIOSTools(runner: runner)
    try await tools.setAppearance(phone, dark: true)
    try await tools.openURL(phone, "https://example.com")
    try await tools.setLocation(phone, latitude: 48.85, longitude: 2.35)
    try await tools.clearLocation(phone)
    try await tools.reboot(phone)
    let prefix = "/usr/bin/xcrun devicectl device"
    #expect(runner.commands == [
        "\(prefix) settings appearance --device 0000-UDID --mode dark",
        "\(prefix) process openURL --device 0000-UDID https://example.com",
        "\(prefix) simulate location coordinate --device 0000-UDID --latitude 48.85 --longitude 2.35",
        "\(prefix) simulate location clear --device 0000-UDID",
        "\(prefix) reboot --device 0000-UDID"])
}

@Test func anAppOfAPhoneIsQuitThroughItsOwnProcess() async throws {
    let runner = MockShellRunner()
    let apps = """
        {"result":{"apps":[{"bundleIdentifier":"com.example","url":"file:///private/var/containers/Bundle/Application/ABC/example.app/"}]}}
        """
    let processes = """
        {"result":{"runningProcesses":[
          {"executable":"file:///private/var/containers/Bundle/Application/ABC/example.app/Extensions/Share.appex/Share","processIdentifier":11},
          {"executable":"file:///private/var/containers/Bundle/Application/ABC/example.app/example","processIdentifier":42},
          {"executable":"file:///usr/libexec/logd","processIdentifier":35}]}}
        """
    let prefix = "/usr/bin/xcrun devicectl device"
    runner.responses["\(prefix) info apps --device 0000-UDID -j - --omit-deprecated-fields-in-json --include-all-apps"] = .success(apps)
    runner.responses["\(prefix) info processes --device 0000-UDID -j - --omit-deprecated-fields-in-json"] = .success(processes)
    try await PhysicalIOSTools(runner: runner).terminate(phone, app: "com.example")
    #expect(runner.commands.last == "\(prefix) process terminate --device 0000-UDID --pid 42")
    await #expect(throws: ShellError.self) { try await PhysicalIOSTools(runner: runner).terminate(phone, app: "com.other") }
}

@MainActor
@Test func listModelIncludesPhysicalDevicesWhenEnabled() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl list devices --json"] = .success(#"{"devices":{}}"#)
    runner.responses["/sdk/emulator/emulator -list-avds"] = .success("")
    runner.responses["/sdk/platform-tools/adb devices"] = .success("List of devices attached\n")
    runner.responses["/sdk/platform-tools/adb devices -l"] = .success(adbDevices)
    runner.responses["/usr/bin/xcrun devicectl list devices --timeout 15 -j - --omit-deprecated-fields-in-json"] =
        .success(devicectlJSON)
    let vm = DeviceListViewModel(runner: runner, showPhysicalDevices: { true }) { AndroidSDK(root: "/sdk") }
    await vm.refresh()
    #expect(vm.physicalDevices.count == 6)
    #expect(vm.device(id: "0000-UDID")?.name == "My iPhone")
    await vm.refresh()
    #expect(runner.commands.filter { $0.contains("devicectl list") }.count == 1)
}

@MainActor
@Test func listModelSkipsPhysicalDevicesWhenDisabled() async {
    let runner = MockShellRunner()
    let vm = DeviceListViewModel(runner: runner) { AndroidSDK(root: "/sdk") }
    await vm.refresh()
    #expect(vm.physicalDevices.isEmpty)
    #expect(!runner.commands.contains { $0.contains("devicectl") || $0.hasSuffix("devices -l") })
}

@MainActor
@Test func startingPhysicalDeviceFailsClearly() async {
    let vm = DeviceListViewModel(runner: MockShellRunner()) { AndroidSDK(root: "/sdk") }
    await vm.perform(.start, on: phone)
    #expect(vm.rowErrors[phone.id]?.contains("Physical devices") == true)
}

@Test func aCapabilityThePhoneLacksIsSaidPlainly() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun devicectl device reboot --device 0000-UDID"] = .failure(ShellError(
        command: "devicectl", exitCode: 1,
        stderr: "ERROR: The capability “Reboot Device” is not supported by this device. (com.apple.dt.CoreDeviceError error 1001 (0x3E9))"))
    do {
        try await PhysicalIOSTools(runner: runner).reboot(phone)
        Issue.record("it should have thrown")
    } catch let error as ShellError {
        #expect(error.stderr == "This phone does not support “Reboot Device”: its iOS or its model lacks it.")
    } catch {
        Issue.record("\(error)")
    }
}

@Test func aPhoneCoreDeviceCannotReachIsSaidPlainly() async {
    let runner = MockShellRunner()
    let tools = PhysicalIOSTools(runner: runner, namer: noNamer, temporaryDirectory: "/tmp")
    let shot = noNamer.path(in: "/out", device: phone, fileExtension: "png")
    runner.responses["/usr/bin/xcrun devicectl device capture screenshot --device 0000-UDID --destination \(shot)"] = .failure(ShellError(
        command: "devicectl", exitCode: 1,
        stderr: "ERROR: The device is not able to fulfill the requested usage assertion requirements. (com.apple.dt.CoreDeviceError error 4016 (0xFB0))"))
    do {
        _ = try await tools.screenshot(phone, directory: "/out")
        Issue.record("it should have thrown")
    } catch let error as ShellError {
        #expect(error.stderr.contains("unlock the phone"))
    } catch {
        Issue.record("\(error)")
    }
}

private let baguetteList = """
{"udid":"SIM-1","name":"iPhone 17 Pro","state":"Booted","runtime":"iOS 27.0"}
{"udid":"0000-UDID","name":"My iPhone","state":"ready","runtime":"","reality":"physical","model":"iPhone 12"}
{"udid":"0000-ASLEEP","name":"Locked iPhone","state":"unavailable","runtime":"","reality":"physical","model":"iPhone 12"}
{"udid":"emulator","name":"sdk","state":"ready","runtime":"","reality":"emulated","model":"sdk"}
"""

@Test func parsesThePhysicalPhonesOfBaguette() {
    let devices = DeviceCtlParser.parseBaguetteDevices(baguetteList)
    #expect(devices.map(\.id) == ["0000-ASLEEP", "0000-UDID"])
    #expect(devices.map(\.state) == [.unavailable, .running])
    #expect(devices.allSatisfy { $0.isPhysical && $0.platform == .ios })
}

@MainActor @Test func aPhoneOnlyBaguetteSeesIsListedAndTheOneBothSeeIsNot() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl list devices --json"] = .success(#"{"devices":{}}"#)
    runner.responses["/sdk/emulator/emulator -list-avds"] = .success("")
    runner.responses["/sdk/platform-tools/adb devices"] = .success("List of devices attached\n")
    runner.responses["/sdk/platform-tools/adb devices -l"] = .success("List of devices attached\n")
    runner.responses["/usr/bin/xcrun devicectl list devices --timeout 15 -j - --omit-deprecated-fields-in-json"] =
        .failure(ShellError(command: "xcrun", exitCode: 72, stderr: "xcrun: error: unable to find utility \"devicectl\""))
    runner.responses["/opt/bin/baguette list"] = .success(baguetteList)
    let vm = DeviceListViewModel(runner: runner, showPhysicalDevices: { true }, locateBaguette: { "/opt/bin/baguette" }) { AndroidSDK(root: "/sdk") }
    await vm.refresh()
    #expect(vm.physicalDevices.map(\.id) == ["0000-ASLEEP", "0000-UDID"])
    #expect(vm.physicalError?.contains("devicectl") == true)
}

@Suite struct PhonePasteTests {
    private func element(_ role: String, _ label: String?, traits: [String] = []) -> ScreenElement {
        ScreenElement(role: role, label: label, x: 10, y: 10, width: 100, height: 40, interactive: true, traits: traits)
    }

    private func tree(_ elements: [ScreenElement]) -> ScreenTree {
        ScreenTree(size: ScreenSize(width: 1170, height: 2532), app: nil, elements: elements)
    }

    @Test func theFocusedFieldIsTheOneToPasteInto() {
        let focused = element("TextField", "Email", traits: ["focused"])
        #expect(PhonePaste.field(in: tree([element("TextField", "Name"), focused, element("Button", "Go")])) == focused)
    }

    @Test func aLoneFieldIsTheOneEvenWithoutFocus() {
        let only = element("SearchField", "Search")
        #expect(PhonePaste.field(in: tree([element("Button", "Go"), only])) == only)
        // two fields and no focus: it cannot be told which
        #expect(PhonePaste.field(in: tree([element("TextField", "A"), element("TextField", "B")])) == nil)
        #expect(PhonePaste.field(in: tree([element("Button", "Go")])) == nil)
    }

    @Test func pasteIsFoundInTheLanguageOfThePhone() {
        let field = element("TextField", "Search", traits: ["focused"])
        for label in ["Paste", "Coller", "Einfügen", "Pegar", "粘贴", "붙여넣기", "COLLER"] {
            #expect(PhonePaste.pasteItem(in: tree([element("Button", "Select"), element("Button", label)]), near: field) != nil, "\(label)")
        }
        // the pill of newer iOS lists Paste as plain text: it counts next to the field and not elsewhere on the page
        let pill = ScreenElement(role: "StaticText", label: "Coller", x: 60, y: field.y - 200, width: 200, height: 44)
        #expect(PhonePaste.pasteItem(in: tree([pill]), near: field) == pill)
        let farAway = ScreenElement(role: "StaticText", label: "Paste", x: 60, y: field.y + 2000, width: 200, height: 44)
        #expect(PhonePaste.pasteItem(in: tree([farAway]), near: field) == nil)
        #expect(PhonePaste.pasteItem(in: tree([element("Button", "Copy")]), near: field) == nil)
        #expect(PhonePaste.isAllowPaste("Autoriser le collage"))
        #expect(!PhonePaste.isAllowPaste("Don't Allow Paste"))
    }
}

private actor Counter {
    var running = 0
    var peak = 0
    var order: [Int] = []
    func enter(_ id: Int) { running += 1; peak = max(peak, running); order.append(id) }
    func leave() { running -= 1 }
}

@Test func readingsOfOneDeviceTakeTurnsAndTheOthersDoNot() async throws {
    let gate = ReadingGate()
    let counter = Counter()
    try await withThrowingTaskGroup(of: Void.self) { group in
        for id in 0..<4 {
            group.addTask {
                try await gate.one(at: "phone") {
                    await counter.enter(id)
                    try await Task.sleep(for: .milliseconds(30))
                    await counter.leave()
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await group.waitForAll()
    }
    #expect(await counter.peak == 1)
    #expect(await counter.order == [0, 1, 2, 3])

    let other = Counter()
    try await withThrowingTaskGroup(of: Void.self) { group in
        for id in ["a", "b"] {
            group.addTask {
                try await gate.one(at: id) {
                    await other.enter(0)
                    try await Task.sleep(for: .milliseconds(50))
                    await other.leave()
                }
            }
        }
        try await group.waitForAll()
    }
    #expect(await other.peak == 2)
}

@Test func onlyAPhoneOnWifiIsWireless() {
    func phone(_ serial: String, physical: Bool = true) -> Device {
        Device(id: serial, name: "HiBreak", platform: .android, osVersion: "Android 14", state: .running, serial: serial, isPhysical: physical)
    }
    #expect(phone("192.168.1.89:5555").isWireless)
    #expect(phone("adb-B651C2B2GEEA-x7Yz._adb-tls-connect._tcp").isWireless)
    #expect(!phone("B651C2B2GEEA006000138").isWireless)
    #expect(!phone("emulator-5554", physical: false).isWireless)
}

@MainActor
@Test func disconnectingAWirelessPhoneRunsAdbDisconnect() async throws {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl list devices --json"] = .success(#"{"devices":{}}"#)
    runner.responses["/sdk/emulator/emulator -list-avds"] = .success("")
    runner.responses["/sdk/platform-tools/adb devices"] = .success("List of devices attached\n")
    runner.responses["/sdk/platform-tools/adb devices -l"] = .success("List of devices attached\n")
    runner.responses["/sdk/platform-tools/adb disconnect 192.168.1.89:5555"] = .success("disconnected 192.168.1.89:5555\n")
    let vm = DeviceListViewModel(runner: runner, showPhysicalDevices: { true }) { AndroidSDK(root: "/sdk") }
    let phone = Device(id: "192.168.1.89:5555", name: "HiBreak", platform: .android, osVersion: "Android 14", state: .running,
                       serial: "192.168.1.89:5555", isPhysical: true)
    await vm.disconnect(phone)
    #expect(runner.commands.contains("/sdk/platform-tools/adb disconnect 192.168.1.89:5555"))
    #expect(vm.rowErrors[phone.id] == nil)
}
