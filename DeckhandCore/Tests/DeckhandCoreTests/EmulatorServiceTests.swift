import Foundation
import Testing
@testable import DeckhandCore

private func makeService(configIni: String? = "image.sysdir.1=system-images/android-35/google_apis/arm64-v8a/") -> (EmulatorService, MockShellRunner) {
    let runner = MockShellRunner()
    let sdk = AndroidSDK(root: "/sdk")
    let service = EmulatorService(runner: runner, sdk: sdk, avdHome: "/avd") { _ in configIni }
    return (service, runner)
}

private func setupListResponses(_ runner: MockShellRunner) {
    runner.responses["/sdk/emulator/emulator -list-avds"] = .success("Pixel_9_Pro\nPixel_8\n")
    runner.responses["/sdk/platform-tools/adb devices"] = .success("List of devices attached\nemulator-5554\tdevice\n")
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 emu avd name"] = .success("Pixel_9_Pro\r\nOK\r\n")
}

@Test func listMapsRunningStateAndSerial() async throws {
    let (service, runner) = makeService()
    setupListResponses(runner)
    let devices = try await service.listDevices()
    #expect(devices.count == 2)
    let pixel9 = devices.first { $0.name == "Pixel_9_Pro" }
    #expect(pixel9?.state == .running)
    #expect(pixel9?.serial == "emulator-5554")
    let pixel8 = devices.first { $0.name == "Pixel_8" }
    #expect(pixel8?.state == .stopped)
    #expect(pixel8?.serial == nil)
}

@Test func listMarksOfflineEmulatorAsBooting() async throws {
    let (service, runner) = makeService()
    runner.responses["/sdk/emulator/emulator -list-avds"] = .success("Pixel_8\n")
    runner.responses["/sdk/platform-tools/adb devices"] =
        .success("List of devices attached\nemulator-5554\toffline\n")
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 emu avd name"] = .success("Pixel_8\r\nOK\r\n")
    let devices = try await service.listDevices()
    #expect(devices.first?.state == .booting)
    #expect(devices.first?.serial == "emulator-5554")
}

@Test func listReadsApiLevelFromConfig() async throws {
    let (service, runner) = makeService()
    setupListResponses(runner)
    let devices = try await service.listDevices()
    #expect(devices.first?.osVersion == "API 35")
}

@Test func listFallsBackWhenConfigMissing() async throws {
    let (service, runner) = makeService(configIni: nil)
    setupListResponses(runner)
    let devices = try await service.listDevices()
    #expect(devices.first?.osVersion == "Android")
}

@Test func startLaunchesDetachedEmulator() async throws {
    let (service, runner) = makeService()
    try await service.start("Pixel_8")
    #expect(runner.commands == ["detached /sdk/emulator/emulator -avd Pixel_8"])
}

@Test func startSurfacesLaunchFailure() async {
    let (service, runner) = makeService()
    runner.responses["detached /sdk/emulator/emulator -avd Pixel_8"] =
        .failure(ShellError(command: "emulator", exitCode: 1,
                            stderr: "Running multiple emulators with the same AVD"))
    await #expect(throws: ShellError.self) {
        try await service.start("Pixel_8")
    }
}

@Test func stopKillsViaAdb() async throws {
    let (service, runner) = makeService()
    try await service.stop(serial: "emulator-5554")
    #expect(runner.commands == ["/sdk/platform-tools/adb -s emulator-5554 emu kill"])
}

private func makeRunningDevice() -> Device {
    Device(id: "Pixel_9_Pro", name: "Pixel_9_Pro", platform: .android,
           osVersion: "API 35", state: .running, serial: "emulator-5554")
}

private func makeWaitingService(_ runner: MockShellRunner, shutdownTimeout: Duration) -> EmulatorService {
    EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd",
                    shutdownTimeout: shutdownTimeout,
                    shutdownPollInterval: .milliseconds(20)) { _ in nil }
}

@Test func coldBootRunningDeviceKillsThenStartsWithNoSnapshot() async throws {
    let (service, runner) = makeService()
    try await service.coldBoot(makeRunningDevice())
    #expect(runner.commands == [
        "/bin/ps -axo args=",
        "/sdk/platform-tools/adb -s emulator-5554 emu kill",
        "/sdk/platform-tools/adb devices",
        "detached /sdk/emulator/emulator -avd Pixel_9_Pro -no-snapshot-load"
    ])
}

@Test func aRestartKeepsAnEmulatorWithoutAWindowWithoutOne() async throws {
    let (service, runner) = makeService()
    runner.responses["/bin/ps -axo args="] = .success("""
        /sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless -avd Pixel_9 -no-window
        /sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless -avd Pixel_9_Pro -no-audio -gpu host -no-window
        """)
    try await service.coldBoot(makeRunningDevice())
    #expect(runner.commands.last == "detached /sdk/emulator/emulator -avd Pixel_9_Pro -no-snapshot-load -no-window")

    // the same name as the start of another one's is not the same device
    runner.responses["/bin/ps -axo args="] = .success("/sdk/emulator/qemu/x -avd Pixel_9_Pro_2 -no-window\n/sdk/emulator/qemu/x -avd Pixel_9_Pro -gpu host\n")
    try await service.coldBoot(makeRunningDevice())
    #expect(runner.commands.last == "detached /sdk/emulator/emulator -avd Pixel_9_Pro -no-snapshot-load")
}

@Test func restartStopsThenStartsFromTheSavedStateInTheModeItRanIn() async throws {
    let (service, runner) = makeService()
    try await service.restart(makeRunningDevice())
    #expect(runner.commands == [
        "/bin/ps -axo args=",
        "/sdk/platform-tools/adb -s emulator-5554 emu kill",
        "/sdk/platform-tools/adb devices",
        "detached /sdk/emulator/emulator -avd Pixel_9_Pro"
    ])

    runner.responses["/bin/ps -axo args="] = .success("/sdk/emulator/qemu/x -avd Pixel_9_Pro -no-audio -no-window\n")
    try await service.restart(makeRunningDevice())
    #expect(runner.commands.last == "detached /sdk/emulator/emulator -avd Pixel_9_Pro -no-window")
}

@Test func coldBootWaitsForEmulatorToDetachBeforeRelaunching() async throws {
    let runner = MockShellRunner()
    let service = makeWaitingService(runner, shutdownTimeout: .seconds(60))
    runner.sequences["/sdk/platform-tools/adb devices"] = [
        .success("List of devices attached\nemulator-5554\tdevice\n"),
        .success("List of devices attached\nemulator-5554\tdevice\n"),
        .success("List of devices attached\n")
    ]
    try await service.coldBoot(makeRunningDevice())

    let polls = runner.commands.filter { $0 == "/sdk/platform-tools/adb devices" }.count
    #expect(polls > 1)
    #expect(runner.commands.last == "detached /sdk/emulator/emulator -avd Pixel_9_Pro -no-snapshot-load")
}

@Test func coldBootFailsLoudlyRatherThanRelaunchingOverLiveEmulator() async {
    let runner = MockShellRunner()
    let service = makeWaitingService(runner, shutdownTimeout: .milliseconds(100))
    runner.responses["/sdk/platform-tools/adb devices"] =
        .success("List of devices attached\nemulator-5554\tdevice\n")
    await #expect(throws: ShellError.self) {
        try await service.coldBoot(makeRunningDevice())
    }
    #expect(!runner.commands.contains { $0.hasPrefix("detached ") })
}

@Test func wipeStoppedDeviceStartsWithWipeData() async throws {
    let (service, runner) = makeService()
    let device = Device(id: "Pixel_8", name: "Pixel_8", platform: .android,
                        osVersion: "API 34", state: .stopped)
    try await service.wipe(device)
    #expect(runner.commands == ["detached /sdk/emulator/emulator -avd Pixel_8 -wipe-data"])
}

// MARK: Cameras

@Test func theCamerasOfADeviceGoToItsStart() async throws {
    let runner = MockShellRunner()
    runner.responses["/sdk/emulator/emulator -webcam-list"] = .success(
        "Camera 'MacBook Pro Camera' can be specified by label as 'webcam0' or by id as '6C70' and will use pixel format 'NV12'\n"
        + "Camera 'NectarLink Webcam' can be specified by label as 'webcam1' or by id as '8E6C' and will use pixel format 'BGR4'\n")
    // the webcam is kept by its name: the label it has can change with the cameras that are connected
    let setup = AndroidCameraSetup(front: AndroidCameraSource(.webcam, value: "NectarLink Webcam"),
                                   back: AndroidCameraSource(.video, value: "/Users/me/demo.mp4"))
    let service = EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd",
                                  cameraSetup: { $0 == "Pixel_8" ? setup : AndroidCameraSetup() })
    try await service.start("Pixel_8")
    try await service.start("Pixel_9")
    #expect(runner.commands == [
        "/sdk/emulator/emulator -webcam-list",
        "detached /sdk/emulator/emulator -avd Pixel_8 -camera-back videofile:/Users/me/demo.mp4 -camera-front webcam1",
        "detached /sdk/emulator/emulator -avd Pixel_9"])
}

@Test func aCameraTypedInTheLaunchOptionsIsTheirs() async throws {
    let runner = MockShellRunner()
    let options = AndroidLaunchOptions(extraArguments: "-camera-back emulated")
    let service = EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk"), launchOptions: options, avdHome: "/avd",
                                  cameraSetup: { _ in AndroidCameraSetup(front: AndroidCameraSource(.emulated), back: AndroidCameraSource(.virtualScene)) })
    try await service.start("Pixel_8")
    #expect(runner.commands == ["detached /sdk/emulator/emulator -avd Pixel_8 -camera-back emulated -camera-front emulated"])
}

@Test func eachSourceSaysWhatTheEmulatorTakes() {
    let webcams = [AndroidWebcam(label: "webcam0", name: "MacBook Pro Camera"), AndroidWebcam(label: "webcam1", name: "NectarLink Webcam")]
    #expect(AndroidCameraSource.asConfigured.argument() == nil)
    #expect(AndroidCameraSource(.emulated).argument() == "emulated")
    #expect(AndroidCameraSource(.virtualScene).argument() == "virtualscene")
    #expect(AndroidCameraSource(.webcam).argument(webcams: webcams) == "webcam0")
    #expect(AndroidCameraSource(.webcam, value: "NectarLink Webcam").argument(webcams: webcams) == "webcam1")
    #expect(AndroidCameraSource(.webcam, value: "nectarlink").argument(webcams: webcams) == "webcam1")
    #expect(AndroidCameraSource(.webcam, value: "webcam0").argument(webcams: webcams) == "webcam0")
    // a camera that is not connected leaves the device as it is set up
    #expect(AndroidCameraSource(.webcam, value: "Unplugged").argument(webcams: webcams) == nil)
    #expect(AndroidCameraSource(.image, value: "/a.png").argument() == "imagefile:/a.png")
    #expect(AndroidCameraSource(.panorama, value: "/a.jpg").argument() == "image360:/a.jpg")
    // a file source without its file leaves the camera as it is
    #expect(AndroidCameraSource(.video).argument() == nil)
    #expect(AndroidCameraSetup().isDefault)
}

@Test func theCameraChoiceIsKeptForEachDevice() throws {
    let suite = "deckhand-camera-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AndroidCameraStore(defaults: defaults)
    #expect(store.setup(for: "Pixel_8").isDefault)
    let setup = AndroidCameraSetup(back: AndroidCameraSource(.image, value: "/a.png"))
    store.save(setup, for: "Pixel_8")
    #expect(store.setup(for: "Pixel_8") == setup)
    #expect(store.setup(for: "Pixel_9").isDefault)
    store.save(AndroidCameraSetup(), for: "Pixel_8")
    #expect(store.setup(for: "Pixel_8").isDefault)
}

@Test func webcamsAreReadFromTheEmulatorsList() async {
    let runner = MockShellRunner()
    runner.responses["/sdk/emulator/emulator -webcam-list"] = .success("""
        List of web cameras connected to the computer:
         Camera 'MacBook Pro Camera' can be specified by label as 'webcam0' or by id as '6C70' and will use pixel format 'NV12'
         Camera 'NectarLink Webcam' can be specified by label as 'webcam1' or by id as '8E6C' and will use pixel format 'BGR4'
        """)
    let webcams = await EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk")).webcams()
    #expect(webcams == [AndroidWebcam(label: "webcam0", name: "MacBook Pro Camera"), AndroidWebcam(label: "webcam1", name: "NectarLink Webcam")])
}

@Test func aPictureForTheVirtualSceneIsHungThroughTheConsole() async throws {
    let runner = MockShellRunner()
    let tools = EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: CaptureNamer(now: { Date(timeIntervalSince1970: 0) }, prepareDirectory: { _ in }), temporaryDirectory: "/tmp")
    let device = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .running, serial: "emulator-5554")
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 emu virtualscene-image wall /a.png"] = .success("OK\n")
    try await tools.setVirtualSceneImage(device, surface: .wall, path: "/a.png")
    try await tools.setVirtualSceneImage(device, surface: .table, path: nil)
    #expect(runner.commands == ["/sdk/platform-tools/adb -s emulator-5554 emu virtualscene-image wall /a.png",
                                "/sdk/platform-tools/adb -s emulator-5554 emu virtualscene-image table"])
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 emu virtualscene-image wall /bad.png"] = .success("KO: cannot load\n")
    await #expect(throws: ShellError.self) { try await tools.setVirtualSceneImage(device, surface: .wall, path: "/bad.png") }
}
