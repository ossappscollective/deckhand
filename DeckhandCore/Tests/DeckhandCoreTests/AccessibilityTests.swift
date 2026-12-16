import Foundation
import Testing
@testable import DeckhandCore

private let sim = Device(id: "UDID-1", name: "iPhone 16 Pro", platform: .ios, osVersion: "iOS 18", state: .running)
private let phone = Device(id: "P", name: "iPhone", platform: .ios, osVersion: "iOS 18", state: .running, isPhysical: true)
private let avd = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .running, serial: "emulator-5554")
private let adb = "/sdk/platform-tools/adb -s emulator-5554"
private let namer = CaptureNamer(now: { Date(timeIntervalSince1970: 0) }, prepareDirectory: { _ in })

private func simulatorTools(_ runner: MockShellRunner) -> SimulatorTools {
    SimulatorTools(runner: runner, namer: namer, temporaryDirectory: "/tmp")
}

private func emulatorTools(_ runner: MockShellRunner) -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: namer, temporaryDirectory: "/tmp")
}

@Test func eachPlatformHasTheOptionsItCanSwitch() {
    #expect(AccessibilityOption.options(for: .ios) == [.reduceMotion, .reduceTransparency, .increaseContrast,
                                                       .differentiateWithoutColor, .buttonShapes, .invertColors])
    #expect(AccessibilityOption.options(for: .android) == [.reduceMotion, .increaseContrast, .invertColors, .grayscale, .boldText])
}

@Test func aPhoneOnACableHasNoneButAnAndroidPhoneHasThemAll() {
    let androidPhone = Device(id: "A", name: "Pixel", platform: .android, osVersion: "15", state: .running, serial: "A", isPhysical: true)
    #expect(AccessibilityOption.allCases.allSatisfy { !$0.isSupported(for: phone) })
    #expect(AccessibilityOption.options(for: .android).allSatisfy { $0.isSupported(for: androidPhone) })
    #expect(!DeviceTool.accessibility(.reduceMotion, enabled: true).isSupported(for: phone))
    #expect(DeviceTool.accessibility(.reduceMotion, enabled: true).isSupported(for: sim))
    #expect(!DeviceTool.accessibility(.grayscale, enabled: true).isSupported(for: sim))
    #expect(!DeviceTool.accessibility(.buttonShapes, enabled: true).isSupported(for: avd))
}

@Test func aSimulatorSettingIsAPreferenceOfItsAccessibilityDomain() async throws {
    let runner = MockShellRunner()
    try await simulatorTools(runner).setAccessibility(sim, .reduceMotion, enabled: true)
    try await simulatorTools(runner).setAccessibility(sim, .buttonShapes, enabled: false)
    #expect(runner.commands == [
        "/usr/bin/xcrun simctl spawn UDID-1 defaults write com.apple.Accessibility ReduceMotionEnabled -bool true",
        "/usr/bin/xcrun simctl spawn UDID-1 defaults write com.apple.Accessibility ButtonShapesEnabled -bool false"])
}

@Test func increasedContrastOfASimulatorIsAskedOfSimctl() async throws {
    let runner = MockShellRunner()
    try await simulatorTools(runner).setAccessibility(sim, .increaseContrast, enabled: true)
    #expect(runner.commands == ["/usr/bin/xcrun simctl ui UDID-1 increase_contrast enabled"])
}

@Test func aSimulatorSaysWhichSettingsAreOn() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl spawn UDID-1 defaults read com.apple.Accessibility"] = .success("""
    {
        AccessibilityEnabled = 1;
        ButtonShapesEnabled = 1;
        InvertColorsEnabled = 0;
        ReduceMotionEnabled = 1;
    }
    """)
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 increase_contrast"] = .success("enabled\n")
    #expect(await simulatorTools(runner).accessibility(sim) == [.reduceMotion, .buttonShapes, .increaseContrast])
}

@Test func aSimulatorWithNothingWrittenHasNothingOn() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl spawn UDID-1 defaults read com.apple.Accessibility"] = .failure(
        ShellError(command: "defaults", exitCode: 1, stderr: "Domain com.apple.Accessibility does not exist"))
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 increase_contrast"] = .success("disabled\n")
    #expect(await simulatorTools(runner).accessibility(sim).isEmpty)
}

@Test func androidSettingsAreSecureSettings() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    try await tools.setAccessibility(avd, .invertColors, enabled: true)
    try await tools.setAccessibility(avd, .increaseContrast, enabled: true)
    try await tools.setAccessibility(avd, .boldText, enabled: true)
    try await tools.setAccessibility(avd, .boldText, enabled: false)
    #expect(runner.commands == [
        "\(adb) shell settings put secure accessibility_display_inversion_enabled 1",
        "\(adb) shell settings put secure high_text_contrast_enabled 1",
        "\(adb) shell settings put secure font_weight_adjustment 300",
        "\(adb) shell settings put secure font_weight_adjustment 0"])
}

@Test func grayscaleIsTheColorCorrectionOfMonochromacy() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).setAccessibility(avd, .grayscale, enabled: true)
    try await emulatorTools(runner).setAccessibility(avd, .grayscale, enabled: false)
    #expect(runner.commands == [
        "\(adb) shell settings put secure accessibility_display_daltonizer 0",
        "\(adb) shell settings put secure accessibility_display_daltonizer_enabled 1",
        "\(adb) shell settings put secure accessibility_display_daltonizer_enabled 0"])
}

@Test func reduceMotionOnAndroidIsTheAnimationsOff() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).setAccessibility(avd, .reduceMotion, enabled: true)
    #expect(runner.commands.allSatisfy { $0.hasSuffix(" 0") } && runner.commands.count == 3)
}

@Test func anAndroidDeviceSaysWhichSettingsAreOn() async {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell settings list secure"] = .success("""
    accessibility_display_inversion_enabled=1
    accessibility_display_daltonizer_enabled=1
    accessibility_display_daltonizer=0
    font_weight_adjustment=0
    high_text_contrast_enabled=0
    """)
    runner.responses["\(adb) shell settings list global"] = .success("animator_duration_scale=0.0\nwindow_animation_scale=1.0\n")
    #expect(await emulatorTools(runner).accessibility(avd) == [.reduceMotion, .invertColors, .grayscale])
}

@Test func aColorCorrectionOtherThanGrayscaleIsNotGrayscale() {
    let on = AccessibilityState.android(secure: "accessibility_display_daltonizer_enabled=1\naccessibility_display_daltonizer=12\n"
                                        + "font_weight_adjustment=300", global: "animator_duration_scale=1.0")
    #expect(on == [.boldText])
}
