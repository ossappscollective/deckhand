import Foundation
import Testing
@testable import DeckhandCore

private let fixedNamer = CaptureNamer(now: { Date(timeIntervalSince1970: 0) }, prepareDirectory: { _ in })
private let timestamp: String = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: Date(timeIntervalSince1970: 0))
}()

private let sim = Device(id: "UDID-1", name: "iPhone 16 Pro", platform: .ios, osVersion: "iOS 18", state: .running)
private let avd = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35",
                         state: .running, serial: "emulator-5554")
private let adb = "/sdk/platform-tools/adb -s emulator-5554"

private func simulatorTools(_ runner: MockShellRunner) -> SimulatorTools {
    SimulatorTools(runner: runner, namer: fixedNamer, temporaryDirectory: "/tmp")
}

private func emulatorTools(_ runner: MockShellRunner) -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: fixedNamer, temporaryDirectory: "/tmp")
}

@Test func simulatorScreenshotNamesFileAfterDevice() async throws {
    let runner = MockShellRunner()
    let path = try await simulatorTools(runner).screenshot(sim, directory: "/out")
    #expect(path == "/out/iPhone_16_Pro-\(timestamp).png")
    #expect(runner.commands == ["/usr/bin/xcrun simctl io UDID-1 screenshot --type=png \(path)"])
}

@Test func simulatorRecordingStartsDetachedAndStopsWithSigint() async throws {
    let runner = MockShellRunner()
    let tools = simulatorTools(runner)
    let path = try await tools.startRecording(sim, directory: "/out")
    try await tools.stopRecording(sim)
    #expect(runner.commands == [
        "detached /usr/bin/xcrun simctl io UDID-1 recordVideo --codec=h264 --force \(path)",
        "/usr/bin/pkill -INT -f simctl io UDID-1 recordVideo"])
}

@Test func simulatorSimpleCommands() async throws {
    let runner = MockShellRunner()
    let tools = simulatorTools(runner)
    try await tools.setAppearance(sim, dark: true)
    try await tools.openURL(sim, "https://example.com/?a=1&b=2")
    try await tools.setLocation(sim, latitude: 48.85, longitude: 2.35)
    try await tools.clearLocation(sim)
    try await tools.setCleanStatusBar(sim, clean: false)
    try await tools.launch(sim, app: "com.apple.Maps")
    try await tools.terminate(sim, app: "com.apple.Maps")
    try await tools.uninstall(sim, app: "com.example")
    #expect(runner.commands == [
        "/usr/bin/xcrun simctl ui UDID-1 appearance dark",
        "/usr/bin/xcrun simctl openurl UDID-1 https://example.com/?a=1&b=2",
        "/usr/bin/xcrun simctl location UDID-1 set 48.85,2.35",
        "/usr/bin/xcrun simctl location UDID-1 clear",
        "/usr/bin/xcrun simctl status_bar UDID-1 clear",
        "/usr/bin/xcrun simctl launch UDID-1 com.apple.Maps",
        "/usr/bin/xcrun simctl terminate UDID-1 com.apple.Maps",
        "/usr/bin/xcrun simctl uninstall UDID-1 com.example"])
}

private let listAppsOutput = """
{
    "com.apple.Maps" =     {
        ApplicationType = System;
        CFBundleDisplayName = Maps;
        CFBundleIdentifier = "com.apple.Maps";
    };
    "com.example.app" =     {
        ApplicationType = User;
        CFBundleName = Example;
        CFBundleIdentifier = "com.example.app";
    };
}
"""

@Test func parsesSimulatorApps() {
    let apps = SimctlParser.parseApps(listAppsOutput)
    #expect(apps.map(\.id) == ["com.example.app", "com.apple.Maps"])
    #expect(apps.map(\.name) == ["Example", "Maps"])
    #expect(apps.map(\.isSystem) == [false, true])
}

@Test func simulatorListAppsHidesSystemUnlessAsked() async throws {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl listapps UDID-1"] = .success(listAppsOutput)
    let tools = simulatorTools(runner)
    #expect(try await tools.listApps(sim, includeSystem: false).map(\.id) == ["com.example.app"])
    #expect(try await tools.listApps(sim, includeSystem: true).count == 2)
}

@Test func emulatorScreenshotPullsThenCleansUp() async throws {
    let runner = MockShellRunner()
    let path = try await emulatorTools(runner).screenshot(avd, directory: "/out")
    #expect(path == "/out/Pixel_8-\(timestamp).png")
    #expect(Array(runner.commands.prefix(2)) == [
        "\(adb) shell screencap -p /sdcard/deckhand-screenshot.png",
        "\(adb) pull /sdcard/deckhand-screenshot.png \(path)"])
}

@Test func emulatorRecordingUsesConsole() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    let path = try await tools.startRecording(avd, directory: "/out")
    try await tools.stopRecording(avd)
    #expect(path.hasSuffix(".webm"))
    #expect(runner.commands == ["\(adb) emu screenrecord start --time-limit 600 \(path)",
                                "\(adb) emu screenrecord stop"])
}

@Test func emulatorQuotesRemoteShellArguments() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    try await tools.openURL(avd, "https://example.com/?a=1&b=2")
    try await tools.launch(avd, app: "com.example")
    try await tools.clearData(avd, app: "com.example")
    #expect(runner.commands == [
        "\(adb) shell am start -a android.intent.action.VIEW -d 'https://example.com/?a=1&b=2'",
        "\(adb) shell monkey -p 'com.example' -c android.intent.category.LAUNCHER 1",
        "\(adb) shell pm clear 'com.example'"])
}

@Test func emulatorSimpleCommands() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    try await tools.setAppearance(avd, dark: false)
    try await tools.setLocation(avd, latitude: 48.85, longitude: 2.35)
    try await tools.setShowTaps(avd, enabled: true)
    try await tools.reboot(avd)
    try await tools.uninstall(avd, app: "com.example")
    #expect(runner.commands == [
        "\(adb) shell cmd uimode night no",
        "\(adb) emu geo fix 2.35 48.85",
        "\(adb) shell settings put system show_touches 1",
        "\(adb) reboot",
        "\(adb) uninstall com.example"])
}

@Test func emulatorAnimationsTouchAllThreeScales() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).setAnimations(avd, enabled: false)
    #expect(runner.commands == [
        "\(adb) shell settings put global window_animation_scale 0",
        "\(adb) shell settings put global transition_animation_scale 0",
        "\(adb) shell settings put global animator_duration_scale 0"])
}

@Test func emulatorListAppsMarksSystemPackages() async throws {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell pm list packages -3"] = .success("package:com.example\r\n")
    runner.responses["\(adb) shell pm list packages"] = .success("package:com.android.settings\npackage:com.example\n")
    let tools = emulatorTools(runner)
    #expect(try await tools.listApps(avd, includeSystem: false).map(\.id) == ["com.example"])
    let all = try await tools.listApps(avd, includeSystem: true)
    #expect(all.map(\.isSystem) == [true, false])
}

@Test func emulatorToolRequiresRunningDevice() async {
    let stopped = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .stopped)
    await #expect(throws: ShellError.self) {
        try await emulatorTools(MockShellRunner()).rotate(stopped)
    }
}

@Test func installPassesApkStraightThrough() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).install(avd, source: "/tmp/app.apk")
    #expect(runner.commands == ["\(adb) install -r -t -d /tmp/app.apk"])
}

@Test func installDownloadsUrlThenRejectsUnknownArchive() async throws {
    let runner = MockShellRunner()
    let directory = NSTemporaryDirectory() + "DeckhandTests-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let resolver = AppPackageResolver(runner: runner, fileExtension: "apk", temporaryDirectory: directory)
    await #expect(throws: ShellError.self) {
        _ = try await resolver.resolve("https://example.com/build")
    }
    #expect(runner.commands.first?.hasPrefix("/usr/bin/curl -fL --silent --show-error -o ") == true)
    #expect(runner.commands.first?.hasSuffix(" https://example.com/build") == true)
}

@Test func resolverUnpacksTarballAndFindsApp() async throws {
    let directory = NSTemporaryDirectory() + "DeckhandTests-\(UUID().uuidString)"
    let payload = "\(directory)/payload/Example.app"
    try FileManager.default.createDirectory(atPath: payload, withIntermediateDirectories: true)
    try "x".write(toFile: payload + "/Info.plist", atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let archive = "\(directory)/build.tar.gz"
    try await ProcessShellRunner().run("/usr/bin/tar", ["-czf", archive, "-C", "\(directory)/payload", "Example.app"])

    let resolver = AppPackageResolver(runner: ProcessShellRunner(), fileExtension: "app", temporaryDirectory: directory)
    let resolved = try await resolver.resolve(archive)
    #expect(resolved.hasSuffix("/unpacked/Example.app"))
    #expect(FileManager.default.fileExists(atPath: resolved + "/Info.plist"))
}

@Test func toolSupportMatchesPlatform() {
    #expect(DeviceTool.rotate.isSupported(on: .android))
    #expect(DeviceTool.rotate.isSupported(on: .ios))
    #expect(DeviceTool.statusBar(clean: true).isSupported(on: .ios))
    #expect(!DeviceTool.statusBar(clean: true).isSupported(on: .android))
    #expect(DeviceTool.screenshot.isSupported(on: .ios) && DeviceTool.screenshot.isSupported(on: .android))
}

@MainActor
private func makeToolsModel(_ runner: MockShellRunner, format: RecordingFormat = .mp4VeryFast,
                            ffmpeg: String? = "/opt/homebrew/bin/ffmpeg") -> DeviceToolsViewModel {
    DeviceToolsViewModel(runner: runner, finalizeDelay: .milliseconds(1), captureDirectory: { "/nonexistent-deckhand" },
                         recordingFormat: { format }, locateFFmpeg: { ffmpeg }) {
        AndroidSDK(root: "/sdk")
    }
}

/// The file the emulator was told to record to.
private func recordedPath(_ runner: MockShellRunner) -> String {
    runner.commands.first { $0.contains("emu screenrecord start") }?.split(separator: " ").last.map(String.init) ?? ""
}

private func ffmpegCommand(_ path: String, preset: String, ffmpeg: String = "/opt/homebrew/bin/ffmpeg") -> String {
    let mp4 = (path as NSString).deletingPathExtension + ".mp4"
    return ([ffmpeg] + VideoConverter.arguments(from: path, to: mp4, preset: preset)).joined(separator: " ")
}

@MainActor
@Test func toolsModelFetchesNothingUntilAsked() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    #expect(runner.commands.isEmpty)
    #expect(vm.appsState == .idle)
    runner.responses["\(adb) shell pm list packages -3"] = .success("package:com.example\n")
    await vm.loadApps(for: avd)
    #expect(vm.appsState == .loaded)
    #expect(vm.apps.map(\.id) == ["com.example"])
    #expect(runner.commands == ["\(adb) shell pm list packages -3"])
}

@MainActor
@Test func toolsModelReportsAppListFailure() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl listapps UDID-1"] =
        .failure(ShellError(command: "simctl", exitCode: 1, stderr: "Invalid device"))
    let vm = makeToolsModel(runner)
    await vm.loadApps(for: sim)
    #expect(vm.appsError == "Invalid device")
    #expect(vm.apps.isEmpty)
}

@MainActor
@Test func toolsModelRejectsUnsupportedTool() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.animations(enabled: false), on: sim)
    #expect(vm.message?.isError == true)
    #expect(runner.commands.isEmpty)
}

@MainActor
@Test func toolsModelTracksRecordingLifecycle() async throws {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    #expect(vm.recordingStart(of: avd) == nil)
    let before = Date()
    await vm.perform(.startRecording, on: avd)
    #expect(vm.isRecording(avd))
    // the clock over the picture counts from here
    #expect(try #require(vm.recordingStart(of: avd)) >= before)
    await vm.perform(.stopRecording, on: avd)
    #expect(!vm.isRecording(avd))
    #expect(vm.recordingStart(of: avd) == nil)
    #expect(vm.message?.text.hasPrefix("Saved ") == true)
}

@MainActor
@Test func toolsModelRefusesStopWithoutRecording() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.stopRecording, on: avd)
    #expect(vm.message?.isError == true)
    #expect(runner.commands.isEmpty)
}

@MainActor
@Test func toolsModelUninstallReloadsApps() async {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell pm list packages -3"] = .success("")
    let vm = makeToolsModel(runner)
    await vm.perform(.uninstall(app: "com.example"), on: avd)
    #expect(runner.commands == ["\(adb) uninstall com.example", "\(adb) shell pm list packages -3"])
}

@MainActor
@Test func toolsModelSurfacesShellErrors() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 appearance dark"] =
        .failure(ShellError(command: "simctl", exitCode: 1, stderr: "Unable to set appearance"))
    let vm = makeToolsModel(runner)
    await vm.perform(.appearance(dark: true), on: sim)
    #expect(vm.message == DeviceToolsViewModel.Message(text: "Unable to set appearance", isError: true))
    #expect(!vm.isWorking)
}

private func bundleTools(_ runner: MockShellRunner, bundletool: String? = "/bt/bundletool") -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: fixedNamer,
                  temporaryDirectory: "/tmp", locateBundletool: { bundletool })
}

@Test func installBuildsAndInstallsAnAab() async throws {
    let runner = MockShellRunner()
    try await bundleTools(runner).install(avd, source: "/tmp/app.aab")
    #expect(runner.commands.count == 2)
    let build = runner.commands[0]
    #expect(build.hasPrefix("/bt/bundletool build-apks --bundle=/tmp/app.aab --output=/tmp/deckhand-"))
    #expect(build.hasSuffix(".apks --connected-device --device-id=emulator-5554 --adb=/sdk/platform-tools/adb --overwrite"))
    #expect(runner.commands[1].hasPrefix("/bt/bundletool install-apks --apks=/tmp/deckhand-"))
    #expect(runner.commands[1].hasSuffix(".apks --device-id=emulator-5554 --adb=/sdk/platform-tools/adb"))
}

@Test func installTakesAnExistingApksSet() async throws {
    let runner = MockShellRunner()
    try await bundleTools(runner).install(avd, source: "/tmp/app.apks")
    #expect(runner.commands == ["/bt/bundletool install-apks --apks=/tmp/app.apks --device-id=emulator-5554 --adb=/sdk/platform-tools/adb"])
}

@Test func aabWithoutBundletoolExplainsHowToInstallIt() async {
    let runner = MockShellRunner()
    do {
        try await bundleTools(runner, bundletool: nil).install(avd, source: "/tmp/app.aab")
        Issue.record("expected failure")
    } catch let error as MissingToolError {
        #expect(error.tool == .bundletool)
        #expect(error.errorDescription?.contains("brew install bundletool") == true)
    } catch {
        Issue.record("wrong error \(error)")
    }
    #expect(runner.commands.isEmpty)
}

@Test func simulatorRelaunchTerminatesTheRunningApp() async throws {
    let runner = MockShellRunner()
    try await simulatorTools(runner).relaunch(sim, app: "com.example")
    #expect(runner.commands == ["/usr/bin/xcrun simctl launch --terminate-running-process UDID-1 com.example"])
    #expect(DeviceTool.relaunch(app: "x").isSupported(for: sim))
    #expect(!DeviceTool.relaunch(app: "x").isSupported(for: avd))
}

@MainActor
@Test func relaunchFromTheToolsReachesTheSimulator() async {
    let runner = MockShellRunner()
    let model = makeToolsModel(runner)
    await model.perform(.relaunch(app: "com.example"), on: sim)
    #expect(runner.commands == ["/usr/bin/xcrun simctl launch --terminate-running-process UDID-1 com.example"])
    #expect(model.message?.text == "Relaunched com.example")
}

@Test func simulatorTogglesAppearanceToTheOtherMode() async throws {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 appearance"] = .success("light\n")
    let dark = try await simulatorTools(runner).toggleAppearance(sim)
    #expect(dark)
    #expect(runner.commands.last == "/usr/bin/xcrun simctl ui UDID-1 appearance dark")
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 appearance"] = .success("dark\n")
    #expect(try await simulatorTools(runner).toggleAppearance(sim) == false)
    #expect(runner.commands.last == "/usr/bin/xcrun simctl ui UDID-1 appearance light")
}

@Test func emulatorTogglesAppearanceAndStepsTextSize() async throws {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell cmd uimode night"] = .success("Night mode: no\n")
    #expect(try await emulatorTools(runner).toggleAppearance(avd))
    #expect(runner.commands.last == "\(adb) shell cmd uimode night yes")

    runner.responses["\(adb) shell settings get system font_scale"] = .success("1.0\n")
    try await emulatorTools(runner).changeTextSize(avd, larger: true)
    #expect(runner.commands.last == "\(adb) shell settings put system font_scale 1.15")
    runner.responses["\(adb) shell settings get system font_scale"] = .success("null\n")
    try await emulatorTools(runner).changeTextSize(avd, larger: false)
    #expect(runner.commands.last == "\(adb) shell settings put system font_scale 0.85")
    runner.responses["\(adb) shell settings get system font_scale"] = .success("1.3\n")
    try await emulatorTools(runner).changeTextSize(avd, larger: true)
    #expect(runner.commands.last == "\(adb) shell settings put system font_scale 1.3")
}

@Test func simulatorStepsTextSize() async throws {
    let runner = MockShellRunner()
    try await simulatorTools(runner).changeTextSize(sim, larger: false)
    #expect(runner.commands.last == "/usr/bin/xcrun simctl ui UDID-1 content_size decrement")
}

@Test func emulatorNetworkIsSlowedThroughTheConsoleAndCutWithAirplaneMode() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).setNetwork(avd, NetworkConditions(name: "3G", latencyMs: 100, downKbps: 780, upKbps: 330))
    #expect(runner.commands == ["\(adb) emu network speed 330:780", "\(adb) emu network delay 100",
                                "\(adb) shell cmd connectivity airplane-mode disable"])
    try await emulatorTools(runner).setNetwork(avd, .online)
    #expect(runner.commands.suffix(3) == ["\(adb) emu network speed full", "\(adb) emu network delay none",
                                          "\(adb) shell cmd connectivity airplane-mode disable"])
    try await emulatorTools(runner).setNetwork(avd, .offlineProfile)
    #expect(runner.commands.last == "\(adb) shell cmd connectivity airplane-mode enable")
}

@Test func androidRotatesAQuarterTurnThroughTheWindowManager() async throws {
    let window = "\(adb) shell dumpsys display | grep -m1 -o 'mCurrentOrientation=[0-9]'"
    let runner = MockShellRunner()
    runner.responses[window] = .success("mCurrentOrientation=0\n")
    try await emulatorTools(runner).rotate(avd)
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 3")   // clockwise
    try await emulatorTools(runner).rotate(avd, clockwise: false)
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 1")

    runner.responses[window] = .success("mCurrentOrientation=1\n")   // back to portrait stays locked
    try await emulatorTools(runner).rotate(avd)
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 0")
}

@Test func androidRotationFallsBackToSettingsOnOldVersions() async throws {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell dumpsys display | grep -m1 -o 'mCurrentOrientation=[0-9]'"] = .success("mCurrentOrientation=0\n")
    runner.responses["\(adb) shell cmd window user-rotation lock 3"] = .failure(ShellError(command: "cmd", exitCode: 255, stderr: "Can't find service: window"))
    try await emulatorTools(runner).rotate(avd)
    #expect(runner.commands.suffix(2) == ["\(adb) shell settings put system accelerometer_rotation 0",
                                          "\(adb) shell settings put system user_rotation 3"])
}

@Test func androidRotationFromLandscapeGoesBackToPortraitNotUpsideDown() async throws {
    let orientation = "\(adb) shell dumpsys display | grep -m1 -o 'mCurrentOrientation=[0-9]'"
    let runner = MockShellRunner()
    runner.responses[orientation] = .success("mCurrentOrientation=3\n")
    try await emulatorTools(runner).rotate(avd)                       // clockwise from 3 would be upside down
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 0")
    runner.responses[orientation] = .success("mCurrentOrientation=1\n")
    try await emulatorTools(runner).rotate(avd, clockwise: false)     // counterclockwise from 1 would be too
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 0")
    try await emulatorTools(runner).rotate(avd)                       // clockwise from 1 is portrait
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 0")
    runner.responses[orientation] = .success("mCurrentOrientation=0\n")
    try await emulatorTools(runner).rotate(avd, clockwise: false)
    #expect(runner.commands.last == "\(adb) shell cmd window user-rotation lock 1")
}

@Test func simulatorRotatesThroughBaguetteAndNeverUpsideDown() async throws {
    let runner = MockShellRunner()
    let tools = SimulatorTools(runner: runner, namer: fixedNamer, temporaryDirectory: "/tmp", locateBaguette: { "/bin/baguette" })
    try await tools.setOrientation(sim, .landscapeRight)
    #expect(runner.commands == ["/bin/baguette orientation --udid UDID-1 landscape-right"])
    #expect(SimulatorOrientation.portrait.turned(clockwise: true) == .landscapeRight)
    #expect(SimulatorOrientation.portrait.turned(clockwise: false) == .landscapeLeft)
    #expect(SimulatorOrientation.landscapeRight.turned(clockwise: true) == .portrait)
    #expect(SimulatorOrientation.landscapeLeft.turned(clockwise: false) == .portrait)
}

@Test func simulatorRotationNeedsBaguette() async throws {
    let tools = SimulatorTools(runner: MockShellRunner(), namer: fixedNamer, temporaryDirectory: "/tmp", locateBaguette: { nil })
    await #expect(throws: MissingToolError(.baguette, for: "Rotating a simulator")) { try await tools.setOrientation(sim, .landscapeLeft) }
}

@MainActor
@Test func aMissingToolReachesTheMessageWithItsProject() {
    let message = DeviceToolsViewModel.failure(MissingToolError(.baguette, for: "Rotating a simulator"))
    #expect(message.isError)
    #expect(message.missingTool == .baguette)
    #expect(message.text.contains("brew install baguette"))
    #expect(OptionalTool.baguette.homepage.absoluteString == "https://github.com/tddworks/baguette")
    #expect(DeviceToolsViewModel.failure(ShellError(command: "x", exitCode: 1, stderr: "boom")).missingTool == nil)
}

@MainActor
@Test func aCornerScreenshotIsHandedOverInsteadOfRevealed() async {
    let runner = MockShellRunner()
    let tools = makeToolsModel(runner)
    var captured: [String] = []
    tools.onScreenshotCaptured = { captured.append($0) }

    await tools.screenshotToCorner(sim)
    #expect(captured.count == 1)
    #expect(captured.first?.hasSuffix(".png") == true)
    // a thumbnail's file goes to the temporary folder, not to the capture folder
    #expect(captured.first?.contains("Deckhand Screenshots") == true)
    #expect(!runner.commands.contains { $0.hasPrefix("/usr/bin/open -R") })

    // the next plain screenshot is revealed as before
    await tools.perform(.screenshot, on: sim)
    #expect(captured.count == 1)
    #expect(runner.commands.contains { $0.hasPrefix("/usr/bin/open -R") })
}

@Test func theScreenshotCacheRemovesOnlyOldFiles() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("cache-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let folder = URL(fileURLWithPath: ScreenshotCache.directory(in: base))
    let old = folder.appendingPathComponent("old.png")
    let fresh = folder.appendingPathComponent("fresh.png")
    try Data("x".utf8).write(to: old)
    try Data("x".utf8).write(to: fresh)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ScreenshotCache.keepsFor - 60)],
                                          ofItemAtPath: old.path)
    _ = ScreenshotCache.directory(in: base)
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: fresh.path))
}


@Test func longActionsNameWhatTheyDo() {
    #expect(DeviceTool.install("/tmp/Build/app.apk").activityTitle == "Installing app.apk")
    #expect(DeviceTool.install("https://example.com/builds/app.tar.gz").activityTitle == "Installing app.tar.gz")
    #expect(DeviceTool.pushFile("/tmp/report.pdf").activityTitle == "Copying report.pdf")
    #expect(DeviceTool.addMedia("/tmp/photo.png").activityTitle == "Adding photo.png")
    #expect(DeviceTool.screenshot.activityTitle == nil)
}

// MARK: Several devices

private let ipad = Device(id: "UDID-2", name: "iPad Pro", platform: .ios, osVersion: "iPadOS 18", state: .running)

@MainActor
@Test func anActionOnSeveralDevicesRunsOnEachAndSaysSoOnce() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.appearance(dark: true), on: [sim, avd])
    #expect(Set(runner.commands) == [
        "/usr/bin/xcrun simctl ui UDID-1 appearance dark",
        "\(adb) shell cmd uimode night yes"])
    #expect(vm.message == DeviceToolsViewModel.Message(text: "Dark mode on · 2 devices", isError: false))
    #expect(vm.message(for: sim)?.text == "Dark mode on")
    #expect(vm.message(for: avd)?.text == "Dark mode on")
    #expect(!vm.isWorking)
}

@MainActor
@Test func aDeviceThatFailsDoesNotStopTheOthers() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 appearance dark"] =
        .failure(ShellError(command: "simctl", exitCode: 1, stderr: "Unable to set appearance"))
    let vm = makeToolsModel(runner)
    await vm.perform(.appearance(dark: true), on: [sim, avd])
    #expect(runner.commands.contains("\(adb) shell cmd uimode night yes"))
    #expect(vm.message == DeviceToolsViewModel.Message(text: "1 of 2 · iPhone 16 Pro: Unable to set appearance", isError: true))
    #expect(vm.message(for: avd)?.isError == false)
    #expect(vm.message(for: sim)?.isError == true)
}

@MainActor
@Test func aDeviceThatCannotDoItIsSkippedAndNamed() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.animations(enabled: false), on: [sim, avd])
    #expect(!runner.commands.contains { $0.contains("UDID-1") })
    #expect(vm.message?.text.hasSuffix("· skipped iPhone 16 Pro") == true)
    #expect(vm.message?.isError == false)
}

@MainActor
@Test func nothingToRunOnSaysSo() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.animations(enabled: false), on: [sim, ipad])
    #expect(vm.message == DeviceToolsViewModel.Message(text: "Not available for iPhone 16 Pro, iPad Pro", isError: true))
    #expect(runner.commands.isEmpty)
}

@MainActor
@Test func theMessagesOfDevicesAreKeptApart() async {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl ui UDID-1 appearance dark"] =
        .failure(ShellError(command: "simctl", exitCode: 1, stderr: "Unable to set appearance"))
    let vm = makeToolsModel(runner)
    await vm.perform(.appearance(dark: true), on: sim)
    await vm.perform(.appearance(dark: true), on: avd)
    #expect(vm.message(for: sim)?.isError == true)
    #expect(vm.message(for: avd)?.isError == false)
    vm.dismissMessage(for: sim)
    #expect(vm.message(for: sim) == nil)
    #expect(vm.message(for: avd) != nil)
}

@Test func aBuildFitsTheDevicesThatTakeItsKind() {
    #expect(DeviceTool.install("/b/app.apk").fits(avd))
    #expect(!DeviceTool.install("/b/app.apk").fits(sim))
    #expect(DeviceTool.install("/b/App.app").fits(sim))
    #expect(DeviceTool.install("https://x.dev/builds/app.tar.gz?token=1").fits(sim))
    #expect(!DeviceTool.install("https://x.dev/builds/app.tar.gz").fits(avd))
    let phone = Device(id: "P", name: "Phone", platform: .ios, osVersion: "iOS", state: .running, isPhysical: true)
    #expect(DeviceTool.install("/b/app.ipa").fits(phone))
    #expect(!DeviceTool.install("/b/app.apk").fits(phone))
    #expect(DeviceTool.screenshot.fits(sim))   // everything that is not an install fits
}

@MainActor
@Test func anInstallOnSeveralDevicesGoesToTheOnesItFitsAndNamesTheRest() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.install("/b/app.apk"), on: [sim, avd])
    #expect(runner.commands.contains { $0.contains("emulator-5554") && $0.contains("install") })
    #expect(!runner.commands.contains { $0.contains("UDID-1") })
    #expect(vm.message?.text == "Installed app · skipped iPhone 16 Pro")
    #expect(vm.message?.isError == false)
}

/// Unpacks for real and records the rest, for the installs that read what an archive held.
private struct UnzippingRunner: ShellRunner {
    let recorder = MockShellRunner()

    func run(_ executable: String, _ arguments: [String]) async throws -> String {
        if executable == "/usr/bin/unzip" { return try await ProcessShellRunner().run(executable, arguments) }
        return try await recorder.run(executable, arguments)
    }

    func launchDetached(_ executable: String, _ arguments: [String], failureWindow: Duration) async throws {}
}

private func makeBundle(named name: String, files: [String], in directory: String) async throws -> String {
    let payload = "\(directory)/payload"
    try FileManager.default.createDirectory(atPath: payload, withIntermediateDirectories: true)
    for file in files { try "x".write(toFile: "\(payload)/\(file)", atomically: true, encoding: .utf8) }
    let bundle = "\(directory)/\(name)"
    try await ProcessShellRunner().run("/bin/sh", ["-c", "cd '\(payload)' && /usr/bin/zip -q '\(bundle)' \(files.joined(separator: " "))"])
    return bundle
}

@Test func installTakesAnApkmAsOneAppOfSeveralSplits() async throws {
    let directory = NSTemporaryDirectory() + "DeckhandTests-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let bundle = try await makeBundle(named: "app.apkm", files: ["info.json", "base.apk", "split_config.en.apk"], in: directory)
    let runner = UnzippingRunner()
    let tools = EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: fixedNamer,
                              temporaryDirectory: directory)
    try await tools.install(avd, source: bundle)
    let command = try #require(runner.recorder.commands.first)
    #expect(runner.recorder.commands.count == 1)
    #expect(command.hasPrefix("\(adb) install-multiple -r -t -d \(directory)/deckhand-"))
    #expect(command.contains("/base.apk "))
    #expect(command.hasSuffix("/split_config.en.apk"))
    #expect(!command.contains("info.json"))
}

@Test func apkmWithoutAnApkSaysSo() async throws {
    let directory = NSTemporaryDirectory() + "DeckhandTests-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let bundle = try await makeBundle(named: "empty.xapk", files: ["manifest.json"], in: directory)
    let runner = UnzippingRunner()
    let tools = EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: fixedNamer,
                              temporaryDirectory: directory)
    await #expect(throws: ShellError.self) { try await tools.install(avd, source: bundle) }
    #expect(runner.recorder.commands.isEmpty)
}


@MainActor
@Test func androidRecordingBecomesAnMP4WhenItStops() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.startRecording, on: avd)
    let path = recordedPath(runner)
    #expect(path.hasSuffix(".webm"))
    await vm.perform(.stopRecording, on: avd)
    #expect(runner.commands.contains(ffmpegCommand(path, preset: "veryfast")))
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text == "Saved \(((path as NSString).deletingPathExtension as NSString).lastPathComponent).mp4")
}

@MainActor
@Test func theFormatOfTheSettingsPicksThePreset() async {
    for (format, preset) in [(RecordingFormat.mp4Fast, "fast"), (.mp4UltraFast, "ultrafast")] {
        let runner = MockShellRunner()
        let vm = makeToolsModel(runner, format: format)
        await vm.perform(.startRecording, on: avd)
        let path = recordedPath(runner)
        await vm.perform(.stopRecording, on: avd)
        #expect(runner.commands.contains(ffmpegCommand(path, preset: preset)), "\(format)")
    }
}

@MainActor
@Test func webmAsRecordedIsLeftAlone() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner, format: .webm)
    await vm.perform(.startRecording, on: avd)
    await vm.perform(.stopRecording, on: avd)
    #expect(runner.commands.allSatisfy { !$0.contains("ffmpeg") })
    #expect(vm.message?.text.hasSuffix(".webm") == true)
}

@MainActor
@Test func withoutFFmpegTheWebmStaysAndTheMessageSaysHowToGetAnMP4() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner, ffmpeg: nil)
    await vm.perform(.startRecording, on: avd)
    await vm.perform(.stopRecording, on: avd)
    #expect(runner.commands.allSatisfy { !$0.contains("ffmpeg") })
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text.contains(".webm") == true)
    #expect(vm.message?.text.contains("brew install ffmpeg") == true)
}

@MainActor
@Test func aConversionThatFailsKeepsTheWebmAndSaysWhy() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.perform(.startRecording, on: avd)
    let path = recordedPath(runner)
    runner.responses[ffmpegCommand(path, preset: "veryfast")] = .failure(ShellError(command: "ffmpeg", exitCode: 1, stderr: "Invalid data found"))
    await vm.perform(.stopRecording, on: avd)
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text.contains(".webm") == true)
    #expect(vm.message?.text.contains("could not be made an MP4") == true)
}

@Test func theVideoConverterWritesNextToTheSourceAndKeepsTheSoundOfAWebm() async throws {
    let runner = MockShellRunner()
    let converter = VideoConverter(runner: runner, locate: { "/opt/homebrew/bin/ffmpeg" })
    let directory = NSTemporaryDirectory() + "dh-video-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let webm = directory + "/Pixel-1.webm"
    try Data("video".utf8).write(to: URL(fileURLWithPath: webm))
    let mp4 = try await converter.convert(webm, as: .mp4VeryFast)
    #expect(mp4 == directory + "/Pixel-1.mp4")
    // the source goes when it worked
    #expect(!FileManager.default.fileExists(atPath: webm))
    let command = try #require(runner.commands.first)
    #expect(command.contains("-c:v libx264 -preset veryfast -crf 28 -pix_fmt yuv420p"))
    #expect(command.contains("-map 0:a:0?"))
    #expect(command.contains("-movflags +faststart"))
    #expect(command.contains("scale=trunc(iw/2)*2:trunc(ih/2)*2"))
    // and with no ffmpeg it says which tool is missing
    let missing = VideoConverter(runner: runner, locate: { nil })
    await #expect(throws: MissingToolError.self) { try await missing.convert(webm, as: .mp4Fast) }
    // WebM as it is asks for nothing
    #expect(try await missing.convert(webm, as: .webm) == webm)
}


// MARK: A phone's own recorder, and GIFs

private let phone = Device(id: "B651C2B2", name: "HiBreak", platform: .android, osVersion: "Android 16", state: .running,
                           serial: "B651C2B2", isPhysical: true)
private let phoneTag = "deckhand-rec-B651C2B2"
private let phoneAdb = "/sdk/platform-tools/adb -s B651C2B2"

@Test func aPhoneCanBeRecorded() {
    #expect(DeviceTool.startRecording.isSupported(for: phone))
    #expect(DeviceTool.stopRecording.isSupported(for: phone))
}

@Test func aPhoneRecordsWithItsOwnScreenrecordInLoopsOfThreeMinutes() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    let path = try await tools.startRecording(phone, directory: "/out")
    #expect(path.hasSuffix(".mp4"))
    // an earlier recording that was left is cleared, then the loop starts on the phone and stays there
    #expect(runner.commands.first == "\(phoneAdb) shell rm -f /sdcard/\(phoneTag).run /sdcard/\(phoneTag)-*.mp4; pkill -INT screenrecord")
    let loop = try #require(runner.commands.last)
    #expect(loop.hasPrefix("detached \(phoneAdb) shell touch /sdcard/\(phoneTag).run; i=0; while [ -e /sdcard/\(phoneTag).run ]; do "))
    #expect(loop.contains("screenrecord --bit-rate 8000000 --time-limit 180 /sdcard/\(phoneTag)-$i.mp4 || break; i=$((i+1)); done"))
    // no console of the emulator
    #expect(runner.commands.allSatisfy { !$0.contains("emu screenrecord") })
}

@Test func stoppingAPhoneBringsTheFileHere() async throws {
    let runner = MockShellRunner()
    runner.responses["\(phoneAdb) shell ls /sdcard/\(phoneTag)-*.mp4"] = .success("/sdcard/\(phoneTag)-0.mp4\n")
    var tools = emulatorTools(runner)
    tools.phoneRecordingSettle = .milliseconds(1)
    let saved = try await tools.stopPhoneRecording(phone, saving: "/out/HiBreak.mp4")
    #expect(saved == ["/out/HiBreak.mp4"])
    #expect(runner.commands.first == "\(phoneAdb) shell rm -f /sdcard/\(phoneTag).run; pkill -INT screenrecord")
    #expect(runner.commands.contains("\(phoneAdb) pull /sdcard/\(phoneTag)-0.mp4 /out/HiBreak.mp4"))
    // and the phone is left clean
    #expect(runner.commands.last == "\(phoneAdb) shell rm -f /sdcard/\(phoneTag)-0.mp4")
}

@Test func aRecordingOfMoreThanThreeMinutesComesInPartsInOrder() async throws {
    let runner = MockShellRunner()
    // ten comes after two, not after one
    runner.responses["\(phoneAdb) shell ls /sdcard/\(phoneTag)-*.mp4"] = .success(
        "/sdcard/\(phoneTag)-10.mp4\r\n/sdcard/\(phoneTag)-2.mp4\n/sdcard/\(phoneTag)-0.mp4\n")
    var tools = emulatorTools(runner)
    tools.phoneRecordingSettle = .milliseconds(1)
    let saved = try await tools.stopPhoneRecording(phone, saving: "/out/HiBreak.mp4")
    #expect(saved == ["/out/HiBreak-1.mp4", "/out/HiBreak-2.mp4", "/out/HiBreak-3.mp4"])
    let pulls = runner.commands.filter { $0.contains(" pull ") }
    #expect(pulls == ["\(phoneAdb) pull /sdcard/\(phoneTag)-0.mp4 /out/HiBreak-1.mp4",
                      "\(phoneAdb) pull /sdcard/\(phoneTag)-2.mp4 /out/HiBreak-2.mp4",
                      "\(phoneAdb) pull /sdcard/\(phoneTag)-10.mp4 /out/HiBreak-3.mp4"])
}

@Test func aPhoneThatRecordedNothingSaysWhy() async {
    let runner = MockShellRunner()
    runner.responses["\(phoneAdb) shell ls /sdcard/\(phoneTag)-*.mp4"] = .failure(ShellError(command: "ls", exitCode: 1, stderr: "No such file"))
    var tools = emulatorTools(runner)
    tools.phoneRecordingSettle = .milliseconds(1)
    await #expect(throws: ShellError.self) { try await tools.stopPhoneRecording(phone, saving: "/out/x.mp4") }
}

@MainActor
@Test func aPhoneRecordingOfSeveralPartsIsJoinedWithoutEncodingAgain() async throws {
    let runner = MockShellRunner()
    runner.responses["\(phoneAdb) shell ls /sdcard/\(phoneTag)-*.mp4"] = .success("/sdcard/\(phoneTag)-0.mp4\n/sdcard/\(phoneTag)-1.mp4\n")
    let vm = makeToolsModel(runner)
    await vm.perform(.startRecording, on: phone)
    #expect(vm.isRecording(phone))
    await vm.perform(.stopRecording, on: phone)
    let join = try #require(runner.commands.first { $0.hasPrefix("/opt/homebrew/bin/ffmpeg ") })
    #expect(join.contains("-f concat -safe 0 -i "))
    #expect(join.contains("-c copy"))
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text.hasPrefix("Saved HiBreak-") == true)
    #expect(vm.message?.text.hasSuffix(".mp4") == true)
}

@MainActor
@Test func withoutFFmpegTheThreeMinuteFilesAreKeptApart() async {
    let runner = MockShellRunner()
    runner.responses["\(phoneAdb) shell ls /sdcard/\(phoneTag)-*.mp4"] = .success("/sdcard/\(phoneTag)-0.mp4\n/sdcard/\(phoneTag)-1.mp4\n")
    let vm = makeToolsModel(runner, ffmpeg: nil)
    await vm.perform(.startRecording, on: phone)
    await vm.perform(.stopRecording, on: phone)
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text.contains("2 parts of three minutes") == true)
    #expect(vm.message?.text.contains("brew install ffmpeg") == true)
}

@Test func theConcatListQuotesWhatItNames() {
    #expect(VideoConverter.concatList(["/out/a.mp4", "/out/it's.mp4"]) == "file '/out/a.mp4'\nfile '/out/it'\\''s.mp4'\n")
}

@Test func aGIFIsMadeNextToTheVideoWithAPaletteOfItsOwn() async throws {
    let runner = MockShellRunner()
    let converter = VideoConverter(runner: runner, locate: { "/opt/homebrew/bin/ffmpeg" })
    let gif = try await converter.gif(from: "/out/Pixel-1.mp4")
    #expect(gif == "/out/Pixel-1.gif")
    let command = try #require(runner.commands.first)
    #expect(command.contains("fps=10,scale=320:-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=128[p];[b][p]paletteuse"))
    #expect(command.hasSuffix("-loop 0 /out/Pixel-1.gif"))
    // sizes that make no sense are held to what does
    _ = try await converter.gif(from: "/out/x.mov", width: 10, fps: 100)
    #expect(runner.commands.last?.contains("fps=30,scale=80:-1") == true)
    await #expect(throws: MissingToolError.self) { try await VideoConverter(runner: runner, locate: { nil }).gif(from: "/out/x.mp4") }
}

@Test func aGIFOfAVideoInWhichNothingMovedSaysWhy() async {
    let runner = MockShellRunner()
    let converter = VideoConverter(runner: runner, locate: { "/opt/homebrew/bin/ffmpeg" })
    let command = (["/opt/homebrew/bin/ffmpeg"] + VideoConverter.gifArguments(from: "/out/still.mp4", to: "/out/still.gif", width: 320, fps: 10)).joined(separator: " ")
    runner.responses[command] = .failure(ShellError(command: "ffmpeg", exitCode: 234, stderr: "Error writing trailer: Invalid argument"))
    do {
        _ = try await converter.gif(from: "/out/still.mp4")
        Issue.record("it should have failed")
    } catch {
        #expect(ErrorMessage.friendly(error).contains("nothing moved on the screen"))
    }
}

@MainActor
@Test func aRecordingGetsAGIFWhenTheSettingsSay() async {
    let runner = MockShellRunner()
    let vm = DeviceToolsViewModel(runner: runner, finalizeDelay: .milliseconds(1), captureDirectory: { "/nonexistent-deckhand" },
                                  recordingFormat: { .mp4VeryFast }, makesGIF: { true }, locateFFmpeg: { "/opt/homebrew/bin/ffmpeg" }) {
        AndroidSDK(root: "/sdk")
    }
    await vm.perform(.startRecording, on: avd)
    let path = recordedPath(runner)
    await vm.perform(.stopRecording, on: avd)
    let mp4 = (path as NSString).deletingPathExtension + ".mp4"
    #expect(runner.commands.contains { $0.hasPrefix("/opt/homebrew/bin/ffmpeg ") && $0.hasSuffix("-loop 0 \((mp4 as NSString).deletingPathExtension).gif") })
    #expect(vm.message?.text.contains(".gif") == true)
}

@MainActor
@Test func aVideoYouAlreadyHaveBecomesAGIFFromTheToolsColumn() async {
    let runner = MockShellRunner()
    let vm = makeToolsModel(runner)
    await vm.makeGIF(of: "/videos/demo.mov", on: avd)
    #expect(vm.message?.isError == false)
    #expect(vm.message?.text.hasPrefix("Saved demo.gif") == true)
    let without = makeToolsModel(MockShellRunner(), ffmpeg: nil)
    await without.makeGIF(of: "/videos/demo.mov", on: avd)
    #expect(without.message?.isError == true)
    #expect(without.message?.text.contains("brew install ffmpeg") == true)
}

// MARK: Share

@Test func sharingTextSendsItToTheAppWithActionSend() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).share(avd, .text("it's a\nlink: https://example.com"), app: "com.example.app")
    #expect(runner.commands == [
        "\(adb) shell am start -a android.intent.action.SEND -t text/plain --es android.intent.extra.TEXT "
            + "'it'\\''s a\nlink: https://example.com' -p 'com.example.app'"])
}

@Test func sharingTextWithNoAppLeavesThePickingToTheSystem() async throws {
    let runner = MockShellRunner()
    try await emulatorTools(runner).share(avd, .text("hello"))
    #expect(runner.commands == ["\(adb) shell am start -a android.intent.action.SEND -t text/plain --es android.intent.extra.TEXT 'hello'"])
}

@Test func sharingAFileHandsOverTheMediaStoreAddressWithPermissionToRead() async throws {
    let runner = MockShellRunner()
    let query = "\(adb) shell content query --uri content://media/external/file --projection _id --where "
        + "'_data='\\''/sdcard/Download/shot.png'\\'''"
    runner.responses[query] = .success("Row: 0 _id=1234\n")
    try await emulatorTools(runner).share(avd, .file("/Users/me/shot.png"), app: "com.example.app")
    #expect(runner.commands == [
        "\(adb) push /Users/me/shot.png /sdcard/Download/shot.png",
        "\(adb) shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d 'file:///sdcard/Download/shot.png'",
        query,
        "\(adb) shell am start -a android.intent.action.SEND -t image/png --eu android.intent.extra.STREAM "
            + "'content://media/external/file/1234' --grant-read-uri-permission -p 'com.example.app'"])
}

@Test func anAppThatTakesNoSharedTextIsSaidSo() async throws {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell am start -a android.intent.action.SEND -t text/plain --es android.intent.extra.TEXT 'hi' -p 'com.nope'"] =
        .success("Starting: Intent { act=android.intent.action.SEND pkg=com.nope }\nError: Activity not started, unable to resolve Intent")
    await #expect(throws: ShellError.self) { try await emulatorTools(runner).share(avd, .text("hi"), app: "com.nope") }
}

private func sharingTools(_ runner: MockShellRunner, apk: String? = "/app/DeckhandHelper.apk") -> EmulatorTools {
    var tools = emulatorTools(runner)
    tools.helperAPK = { apk }
    return tools
}

@Test func sharingSeveralFilesAsksTheHelperToSendThemInOneShare() async throws {
    let runner = MockShellRunner()
    try await sharingTools(runner).share(avd, .files(["/Users/me/a.png", "/Users/me/docs/b.png"]), app: "com.example.app")
    #expect(runner.commands.contains("\(adb) push /Users/me/a.png /sdcard/Download/a.png"))
    #expect(runner.commands.contains("\(adb) push /Users/me/docs/b.png /sdcard/Download/b.png"))
    // the helper reads Download, which Android lets an app do only with access to all files, and only adb can give it
    #expect(runner.commands.contains("\(adb) shell appops set com.deckhand.helper MANAGE_EXTERNAL_STORAGE allow"))
    #expect(runner.commands.last == "\(adb) shell am start -n com.deckhand.helper/.ShareOutActivity --es files "
        + "'a.png\nb.png' --es mime 'image/png' --es mimes 'image/png\nimage/png' --es app 'com.example.app'")
}

@Test func severalFilesOfOneKindShareAsThatKindAndOfManyAsTheirFamilyOrAnything() async throws {
    #expect(EmulatorTools.mimeType(ofFiles: ["/x/a.png", "/x/b.png"]) == "image/png")
    #expect(EmulatorTools.mimeType(ofFiles: ["/x/a.png", "/x/b.jpg"]) == "image/*")
    #expect(EmulatorTools.mimeType(ofFiles: ["/x/a.png", "/x/b.pdf"]) == "*/*")
}

@Test func eachOfSeveralFilesIsHandedOverWithItsOwnType() async throws {
    let runner = MockShellRunner()
    try await sharingTools(runner).share(avd, .files(["/x/a.png", "/x/b.pdf", "/x/c.unknownextension"]))
    #expect(runner.commands.last == "\(adb) shell am start -n com.deckhand.helper/.ShareOutActivity --es files "
        + "'a.png\nb.pdf\nc.unknownextension' --es mime '*/*' --es mimes 'image/png\napplication/pdf\n'")
}

@Test func sharingSeveralFilesWithNoAppLeavesThePickingToTheSystem() async throws {
    let runner = MockShellRunner()
    try await sharingTools(runner).share(avd, .files(["/Users/me/a.pdf", "/Users/me/b.pdf"]))
    #expect(runner.commands.last == "\(adb) shell am start -n com.deckhand.helper/.ShareOutActivity --es files "
        + "'a.pdf\nb.pdf' --es mime 'application/pdf' --es mimes 'application/pdf\napplication/pdf'")
}

@Test func sharingSeveralFilesNeedsTheHelperAppOfTheBuild() async throws {
    let runner = MockShellRunner()
    await #expect(throws: ShellError.self) { try await sharingTools(runner, apk: nil).share(avd, .files(["/x/a.png", "/x/b.png"])) }
    #expect(runner.commands.isEmpty)
}

@Test func twoFilesOfTheSameNameCannotShareAFolder() async throws {
    let runner = MockShellRunner()
    await #expect(throws: ShellError.self) { try await sharingTools(runner).share(avd, .files(["/a/x.png", "/b/x.png"])) }
    #expect(runner.commands.isEmpty)
}

@Test func theIdOfAMediaRowIsReadFromTheQuery() {
    #expect(EmulatorTools.mediaID(inQuery: "Row: 0 _id=42\n") == 42)
    #expect(EmulatorTools.mediaID(inQuery: "No result found.\n") == nil)
    #expect(EmulatorTools.mediaID(inQuery: "") == nil)
}

@Test func sharingIsAnAndroidToolAndAFileShowsItsName() {
    #expect(DeviceTool.share(.text("x"), app: nil).isSupported(on: .android))
    #expect(!DeviceTool.share(.text("x"), app: nil).isSupported(on: .ios))
    #expect(DeviceTool.share(.file("/tmp/shot.png"), app: nil).activityTitle == "Sharing shot.png")
    #expect(DeviceTool.share(.text("x"), app: nil).activityTitle == nil)
    #expect(DeviceTool.share(.files(["/tmp/a.png", "/tmp/b.png", "/tmp/c.png"]), app: nil).activityTitle == "Sharing 3 files")
}

@Test func simulatorRebootShutsDownAndBootsAndWaits() async throws {
    let runner = MockShellRunner()
    try await simulatorTools(runner).reboot(sim)
    #expect(runner.commands == ["/usr/bin/xcrun simctl shutdown UDID-1", "/usr/bin/xcrun simctl boot UDID-1", "/usr/bin/xcrun simctl bootstatus UDID-1"])
}

@Test func clearingASimulatorAppEmptiesItsDataFolderAndNothingElse() async throws {
    let root = NSTemporaryDirectory() + "deckhand-clear-\(UUID().uuidString)/Data/Application/ABC"
    try FileManager.default.createDirectory(atPath: root + "/Documents", withIntermediateDirectories: true)
    try "x".write(toFile: root + "/Documents/a.txt", atomically: true, encoding: .utf8)
    try "meta".write(toFile: root + "/.com.apple.mobile_container_manager.metadata.plist", atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent) }
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl get_app_container UDID-1 com.example data"] = .success(root + "\n")
    try await simulatorTools(runner).clearData(sim, app: "com.example")
    #expect(runner.commands.first == "/usr/bin/xcrun simctl terminate UDID-1 com.example")
    #expect((try FileManager.default.contentsOfDirectory(atPath: root)) == [".com.apple.mobile_container_manager.metadata.plist"])

    // a path that is not an app's data folder is never emptied
    runner.responses["/usr/bin/xcrun simctl get_app_container UDID-1 com.example data"] = .success(NSTemporaryDirectory())
    await #expect(throws: ShellError.self) { try await simulatorTools(runner).clearData(sim, app: "com.example") }
}

@Test func showTapsRebootAndClearDataAreForSimulatorsToo() {
    #expect(DeviceTool.showTaps(enabled: true).isSupported(for: sim))
    #expect(DeviceTool.showTaps(enabled: true).isSupported(for: avd))
    #expect(DeviceTool.reboot.isSupported(for: sim))
    #expect(DeviceTool.clearData(app: "x").isSupported(for: sim))
    #expect(!DeviceTool.animations(enabled: true).isSupported(for: sim))
}

@MainActor
@Test func showingTapsIsRememberedForTheMirror() async {
    let model = DeviceToolsViewModel(runner: MockShellRunner(), locateSDK: { AndroidSDK(root: "/sdk") })
    #expect(!model.showsTaps(on: sim))
    await model.perform(.showTaps(enabled: true), on: sim)
    #expect(model.showsTaps(on: sim))
    await model.perform(.showTaps(enabled: false), on: sim)
    #expect(!model.showsTaps(on: sim))
}

@Test func androidAppLabelsAreReadFromTheDevicesOutput() {
    let labels = AndroidAppLabels.parse("""
    com.google.android.youtube\tYouTube
    com.example.bare\tcom.example.bare
    com.example.blank\t
    failed java.lang.SecurityException: no
    org.fossify.contacts\tContacts\u{20}
    """)
    #expect(labels == ["com.google.android.youtube": "YouTube", "org.fossify.contacts": "Contacts"])
}

@Test func appsAreFoundByNameOrByPackageAndListedByName() {
    let apps = [InstalledApp(id: "com.zed.app", name: "Alpha", isSystem: false),
                InstalledApp(id: "com.alpha.beta", name: "zebra", isSystem: false),
                InstalledApp(id: "com.beta.app", name: "Alpha", isSystem: false)]
    #expect(apps.sorted { InstalledApp.isOrdered($0, before: $1) }.map(\.id) == ["com.beta.app", "com.zed.app", "com.alpha.beta"])
    #expect(apps.filter { $0.matches("ALPHA") }.map(\.id) == ["com.zed.app", "com.alpha.beta", "com.beta.app"])
    #expect(apps.filter { $0.matches("zebra") }.map(\.id) == ["com.alpha.beta"])
    #expect(apps.filter { $0.matches("") }.count == 3)
}

@Test func androidAppWithOneApkIsPulledToAFileNamedAfterThePackage() async throws {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell pm path com.example"] = .success("package:/data/app/~~x/com.example-y/base.apk\n")
    let saved = try await emulatorTools(runner).extractApp(avd, app: "com.example", to: "/nonexistent-out")
    #expect(saved == "/nonexistent-out/com.example.apk")
    #expect(runner.commands.last == "\(adb) pull /data/app/~~x/com.example-y/base.apk /nonexistent-out/com.example.apk")
}

@Test func androidAppInSplitsIsPulledToAFolderOfItsOwn() async throws {
    let directory = NSTemporaryDirectory() + "extract-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runner = MockShellRunner()
    runner.responses["\(adb) shell pm path com.example"] = .success("""
    package:/data/app/x/base.apk
    package:/data/app/x/split_config.arm64_v8a.apk
    """)
    let saved = try await emulatorTools(runner).extractApp(avd, app: "com.example", to: directory)
    #expect(saved == directory + "/com.example")
    #expect(runner.commands.suffix(2) == ["\(adb) pull /data/app/x/base.apk \(saved)/base.apk",
                                          "\(adb) pull /data/app/x/split_config.arm64_v8a.apk \(saved)/split_config.arm64_v8a.apk"])
    // a second copy does not overwrite the first
    #expect(try await emulatorTools(runner).extractApp(avd, app: "com.example", to: directory) == directory + "/com.example 2")
}

@Test func androidAppThatIsNotInstalledSaysSo() async {
    let runner = MockShellRunner()
    runner.responses["\(adb) shell pm path com.gone"] = .success("")
    await #expect(throws: ShellError.self) { try await emulatorTools(runner).extractApp(avd, app: "com.gone", to: "/out") }
}

@Test func simulatorAppIsCopiedWithItsBundleName() async throws {
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl get_app_container UDID-1 com.example app"] =
        .success("/Users/me/Library/Developer/CoreSimulator/Devices/UDID-1/data/Containers/Bundle/Application/ABC/Example.app\n")
    let saved = try await simulatorTools(runner).extractApp(sim, app: "com.example", to: "/nonexistent-out")
    #expect(saved == "/nonexistent-out/Example.app")
    #expect(runner.commands.last == "/usr/bin/ditto /Users/me/Library/Developer/CoreSimulator/Devices/UDID-1/data/Containers/Bundle/Application/ABC/Example.app /nonexistent-out/Example.app")
}

@Test func savingAnAppIsNotOfferedForAnIPhone() {
    let phone = Device(id: "P", name: "iPhone", platform: .ios, osVersion: "iOS 18", state: .running, isPhysical: true)
    #expect(!DeviceTool.extractApp(app: "a", to: "/").isSupported(for: phone))
    #expect(DeviceTool.extractApp(app: "a", to: "/").isSupported(for: sim))
    #expect(DeviceTool.extractApp(app: "a", to: "/").isSupported(for: avd))
}
