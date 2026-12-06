import Foundation
import Testing
@testable import DeckhandCore

@Suite("Device services")
struct DeviceServicesTests {
    let adb = "/sdk/platform-tools/adb"
    let simulator = Device(id: "UDID", name: "iPhone", platform: .ios, osVersion: "27", state: .running)
    let emulator = Device(id: "Pixel", name: "Pixel", platform: .android, osVersion: "35", state: .running, serial: "emulator-5554")
    let phone = Device(id: "ABC", name: "Phone", platform: .android, osVersion: "35", state: .running, serial: "ABC", isPhysical: true)

    private func services(_ runner: MockShellRunner) -> DeviceServices {
        DeviceServices(runner: runner, locateSDK: { AndroidSDK(root: "/sdk") })
    }

    @Test func payloadIsAnApnsAlert() throws {
        let data = try DeviceServices.payload(title: "Hi", body: "There", badge: 3, sound: true)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let aps = try #require(json["aps"] as? [String: Any])
        #expect(aps["badge"] as? Int == 3)
        #expect(aps["sound"] as? String == "default")
        #expect((aps["alert"] as? [String: String])?["title"] == "Hi")
        let quiet = try JSONSerialization.jsonObject(with: DeviceServices.payload(title: "a", body: "b", badge: nil, sound: false)) as? [String: Any]
        #expect((quiet?["aps"] as? [String: Any])?["sound"] == nil)
    }

    @Test func pushNeedsAnAppAndExplainsAnUnauthorizedOne() async throws {
        let runner = MockShellRunner()
        let service = services(runner)
        await #expect(throws: DeviceServicesError.self) { try await service.sendNotification(title: "a", body: "b", app: nil, on: simulator) }
        try await service.sendNotification(title: "a", body: "b", app: "com.x", on: simulator)
        #expect(runner.commands.contains { $0.hasPrefix("/usr/bin/xcrun simctl push UDID com.x ") && $0.hasSuffix(".json") })

        let blocked = DeviceServices(runner: PrefixFailingRunner(), locateSDK: { AndroidSDK(root: "/sdk") })
        await #expect(throws: DeviceServicesError.self) { try await blocked.sendNotification(title: "a", body: "b", app: "com.x", on: simulator) }
    }

    @Test func androidPostsASystemNotification() async throws {
        let runner = MockShellRunner()
        try await services(runner).sendNotification(title: "Hello", body: "World", app: nil, on: emulator)
        #expect(runner.commands == ["\(adb) -s emulator-5554 shell cmd notification post -t Hello deckhand World"])
    }

    @Test func simulatorPermissionsGoThroughSimctl() async throws {
        let runner = MockShellRunner()
        let service = services(runner)
        try await service.setPermission(.photos, .grant, app: "com.x", on: simulator)
        try await service.setPermission(.location, .reset, app: nil, on: simulator)
        #expect(runner.commands == ["/usr/bin/xcrun simctl privacy UDID grant photos com.x", "/usr/bin/xcrun simctl privacy UDID reset location"])
        await #expect(throws: DeviceServicesError.self) { try await service.setPermission(.photos, .grant, app: nil, on: simulator) }
        await #expect(throws: DeviceServicesError.self) { try await service.setPermission(.photos, .grant, app: "com.x", on: emulator) }
    }

    @Test func readsAndChangesAndroidPermissions() async throws {
        let dump = """
          Packages:
            Package [com.x] (abc):
              requested permissions:
                android.permission.CAMERA
              install permissions:
                android.permission.INTERNET: granted=true
              User 0: ceDataInode=1 installed=true
                runtime permissions:
                  android.permission.CAMERA: granted=false, flags=[ USER_SET]
                  android.permission.ACCESS_FINE_LOCATION: granted=true, flags=[ USER_SET|X]
                  android.permission.CAMERA: granted=false, flags=[ ]
                enabledComponents:
                  a.b.C
        """
        let found = DeviceServices.parsePermissions(dump)
        #expect(found == [AndroidPermission(name: "android.permission.ACCESS_FINE_LOCATION", isGranted: true),
                          AndroidPermission(name: "android.permission.CAMERA", isGranted: false)])
        #expect(found[0].shortName == "ACCESS_FINE_LOCATION")

        let runner = MockShellRunner()
        try await services(runner).setAndroidPermission("android.permission.CAMERA", granted: true, app: "com.x", on: phone)
        #expect(runner.commands == ["\(adb) -s ABC shell pm grant com.x android.permission.CAMERA"])
    }

    @Test func languageOfAnAppOnBothPlatforms() async throws {
        let runner = MockShellRunner()
        let service = services(runner)
        try await service.setLanguage("pt_BR", app: "com.x", on: simulator)
        try await service.setLanguage("fr", app: "com.x", on: emulator)
        #expect(runner.commands.contains("/usr/bin/xcrun simctl launch UDID com.x -AppleLanguages (pt-BR) -AppleLocale pt_BR"))
        #expect(runner.commands.contains("\(adb) -s emulator-5554 shell cmd locale set-app-locales com.x --locales fr"))
        await #expect(throws: DeviceServicesError.self) { try await service.setLanguage("not a tag", app: "com.x", on: simulator) }
    }

    @Test func consoleCommandsAreForEmulators() async throws {
        let runner = MockShellRunner()
        let service = services(runner)
        try await service.setBattery(level: 15, charging: false, on: emulator)
        try await service.sendSMS(from: "+15551234", text: "hello there", on: emulator)
        try await service.call(from: "5551234", on: emulator)
        try await service.endCall(from: "5551234", on: emulator)
        try await service.touchFingerprint(on: emulator)
        #expect(runner.commands == [
            "\(adb) -s emulator-5554 emu power capacity 15", "\(adb) -s emulator-5554 emu power status discharging",
            "\(adb) -s emulator-5554 emu sms send +15551234 hello there", "\(adb) -s emulator-5554 emu gsm call 5551234",
            "\(adb) -s emulator-5554 emu gsm cancel 5551234", "\(adb) -s emulator-5554 emu finger touch 1"])
        await #expect(throws: DeviceServicesError.self) { try await service.setBattery(level: 50, charging: nil, on: phone) }
        await #expect(throws: DeviceServicesError.self) { try await service.setBattery(level: 500, charging: nil, on: emulator) }
        await #expect(throws: DeviceServicesError.self) { try await service.sendSMS(from: "no; rm", text: "x", on: emulator) }
    }

    @Test func aConsoleThatSaysKOIsAnError() async {
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 emu gsm call 5551234"] = .success("KO: unknown command\n")
        await #expect(throws: DeviceServicesError.failed("unknown command")) { try await services(runner).call(from: "5551234", on: emulator) }
    }

    @Test func biometricsAreNotificationsOfTheSimulator() async throws {
        let runner = MockShellRunner()
        let service = services(runner)
        try await service.biometric(.enroll, on: simulator)
        try await service.biometric(.noMatch, on: simulator)
        #expect(runner.commands == [
            "/usr/bin/xcrun simctl spawn UDID notifyutil -s com.apple.BiometricKit.enrollmentChanged 1",
            "/usr/bin/xcrun simctl spawn UDID notifyutil -p com.apple.BiometricKit.enrollmentChanged",
            "/usr/bin/xcrun simctl spawn UDID notifyutil -p com.apple.BiometricKit_Sim.pearl.nomatch",
            "/usr/bin/xcrun simctl spawn UDID notifyutil -p com.apple.BiometricKit_Sim.fingerTouch.nomatch"])
        await #expect(throws: DeviceServicesError.self) { try await service.biometric(.match, on: emulator) }
    }
}

extension DeviceServicesTests {
    @Test func findsTheAppInFront() async throws {
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 shell dumpsys activity activities | grep -m3 -E 'topResumedActivity|ResumedActivity'"] =
            .success("  topResumedActivity=ActivityRecord{1a2b u0 com.example.app/.MainActivity t12}\n")
        let service = DeviceServices(runner: runner, locateBaguette: { "/bin/baguette" }, locateSDK: { AndroidSDK(root: "/sdk") })
        #expect(await service.foregroundApp(on: emulator) == "com.example.app")

        runner.responses["/bin/baguette describe-ui --udid UDID"] = .success(
            #"{"screen":{"width":100,"height":200},"role":"AXApplication","label":"Scanner","nodeId":"ax1:udid:4635:1:ab","frame":{"x":0,"y":0,"width":100,"height":200}}"#)
        runner.responses["/usr/bin/xcrun simctl spawn UDID launchctl list"] = .success(
            "PID\tStatus\tLabel\n4635\t0\tUIKitApplication:com.akylas.scanner[1a2b][rb-legacy]\n99\t0\tcom.apple.SpringBoard\n")
        #expect(await service.foregroundApp(on: simulator) == "com.akylas.scanner")

        // the home screen is SpringBoard's, which is not an app of the list
        runner.responses["/bin/baguette describe-ui --udid UDID"] = .success(
            #"{"screen":{"width":100,"height":200},"role":"AXApplication","label":"","nodeId":"ax1:udid:99:1:ab","frame":{"x":0,"y":0,"width":100,"height":200}}"#)
        #expect(await service.foregroundApp(on: simulator) == nil)
        let blind = DeviceServices(runner: runner, locateBaguette: { nil }, locateSDK: { AndroidSDK(root: "/sdk") })
        #expect(await blind.foregroundApp(on: simulator) == nil)
    }
}

private struct PrefixFailingRunner: ShellRunner {
    func run(_ executable: String, _ arguments: [String]) async throws -> String {
        throw ShellError(command: "simctl", exitCode: 211, stderr: "Repository could not save notification. Source is not authorized.")
    }

    func launchDetached(_ executable: String, _ arguments: [String], failureWindow: Duration) async throws {}
}
