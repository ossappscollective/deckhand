import Foundation
import Testing
@testable import DeckhandCore

private let sim = Device(id: "UDID-1", name: "iPhone 16 Pro", platform: .ios, osVersion: "iOS 18", state: .running)
private let phone = Device(id: "P", name: "iPhone", platform: .ios, osVersion: "iOS 18", state: .running, isPhysical: true)
private let avd = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .running, serial: "emulator-5554")
private let adb = "/sdk/platform-tools/adb -s emulator-5554 shell"
private let namer = CaptureNamer(now: { Date(timeIntervalSince1970: 0) }, prepareDirectory: { _ in })

private let gboard = "com.google.android.inputmethod.latin/com.android.inputmethod.latin.LatinIME"
private let voice = "com.google.android.tts/com.google.android.apps.speech.tts.googletts.settings.asr.voiceime.VoiceInputMethodService"
private let helper = "com.callstack.agentdevice.imehelper/.TestInputMethodService"

private func emulatorTools(_ runner: MockShellRunner) -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: namer, temporaryDirectory: "/tmp")
}

private func answering(_ runner: MockShellRunner, current: String, remembered: String = "null", enabled: [String]) {
    runner.responses["\(adb) settings get secure default_input_method"] = .success(current + "\n")
    runner.responses["\(adb) settings get secure agent_device_ime_helper_previous_ime"] = .success(remembered + "\n")
    runner.responses["\(adb) ime list -s"] = .success(enabled.joined(separator: "\n") + "\n")
}

@Test func anInputMethodThatAutomationLeftBehindIsReplacedByTheKeyboardItReplaced() {
    #expect(AndroidKeyboard.visibleMethod(current: helper, remembered: gboard, enabled: [voice, gboard, helper]) == gboard)
    #expect(AndroidKeyboard.visibleMethod(current: "dev.mobile.maestro/.input.MaestroInputMethodService", remembered: nil,
                                          enabled: [voice, gboard]) == gboard)
    // a method that has a keyboard stays; one the tool never said it replaced is found among the enabled ones, voice typing last
    #expect(AndroidKeyboard.visibleMethod(current: gboard, remembered: nil, enabled: [gboard, helper]) == nil)
    #expect(AndroidKeyboard.visibleMethod(current: helper, remembered: "null", enabled: [voice, helper, gboard]) == gboard)
    #expect(AndroidKeyboard.visibleMethod(current: helper, remembered: nil, enabled: [helper]) == nil)
}

@Test func showingTheKeyboardOfAnEmulatorTurnsOnTheSettingAndPutsAVisibleInputMethodBack() async throws {
    let runner = MockShellRunner()
    answering(runner, current: helper, remembered: gboard, enabled: [voice, gboard, helper])
    let said = try await emulatorTools(runner).setSoftKeyboard(avd, show: true)
    #expect(runner.commands.first == "\(adb) settings put secure show_ime_with_hard_keyboard 1")
    #expect(runner.commands.last == "\(adb) ime set '\(gboard)'")
    #expect(said.contains("com.google.android.inputmethod.latin"))
}

@Test func anInputMethodWithAKeyboardIsLeftAloneWhenTheKeyboardIsShown() async throws {
    let runner = MockShellRunner()
    answering(runner, current: gboard, enabled: [gboard, helper])
    _ = try await emulatorTools(runner).setSoftKeyboard(avd, show: true)
    #expect(!runner.commands.contains { $0.contains("ime set") })
}

@Test func lettingTheDeviceDecideTurnsTheSettingOffAndKeepsTheInputMethod() async throws {
    let runner = MockShellRunner()
    _ = try await emulatorTools(runner).setSoftKeyboard(avd, show: false)
    #expect(runner.commands == ["\(adb) settings put secure show_ime_with_hard_keyboard 0"])
}

@Test func aSimulatorShowsItsKeyboardWhenNoHardwareKeyboardIsConnected() throws {
    let calls = CallLog()
    var tools = SimulatorTools(runner: MockShellRunner(), namer: namer, temporaryDirectory: "/tmp")
    tools.connectHardwareKeyboard = { udid, connected in calls.add("\(udid) \(connected)"); return nil }
    try tools.setSoftKeyboard(sim, show: true)
    try tools.setSoftKeyboard(sim, show: false)
    #expect(calls.all == ["UDID-1 false", "UDID-1 true"])
}

@Test func aSimulatorThatRefusesSaysWhy() {
    var tools = SimulatorTools(runner: MockShellRunner(), namer: namer, temporaryDirectory: "/tmp")
    tools.connectHardwareKeyboard = { _, _ in "CoreSimulator did not accept it" }
    #expect(throws: MCPToolError.self) { try tools.setSoftKeyboard(sim, show: true) }
}

@Test func theKeyboardIsAToolOfSimulatorsAndAndroidDevicesButNotOfAnIPhoneOnACable() {
    let androidPhone = Device(id: "A", name: "Pixel", platform: .android, osVersion: "15", state: .running, serial: "A", isPhysical: true)
    let tool = DeviceTool.softKeyboard(show: true)
    #expect(tool.isSupported(for: sim))
    #expect(tool.isSupported(for: avd))
    #expect(tool.isSupported(for: androidPhone))
    #expect(!tool.isSupported(for: phone))
}

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    func add(_ call: String) { lock.withLock { calls.append(call) } }
    var all: [String] { lock.withLock { calls } }
}
