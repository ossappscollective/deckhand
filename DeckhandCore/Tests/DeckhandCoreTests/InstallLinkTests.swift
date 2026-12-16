import Foundation
import Testing
@testable import DeckhandCore

private func parse(_ text: String) -> InstallRequest? { URL(string: text).flatMap(InstallLink.parse) }

@Test func parsesOrbitDownloadLinks() {
    let request = parse("expo-orbit:///download?url=https%3A%2F%2Fexpo.dev%2Fartifacts%2Feas%2Fabc.tar.gz")
    #expect(request?.url.absoluteString == "https://expo.dev/artifacts/eas/abc.tar.gz")
    #expect(request?.platform == .ios)
}

@Test func infersAndroidFromApk() {
    #expect(parse("expo-orbit://download?url=https://expo.dev/a/b.apk")?.platform == .android)
}

@Test func explicitPlatformWins() {
    #expect(parse("deckhand://install?url=https://x.dev/build.zip&platform=android")?.platform == .android)
    #expect(parse("deckhand://install?url=https://x.dev/build.zip")?.platform == nil)
}

@Test func rejectsOtherSchemesAndNonWebTargets() {
    #expect(parse("https://example.com/?url=https://x.dev/a.apk") == nil)
    #expect(parse("expo-orbit:///download") == nil)
    #expect(parse("expo-orbit:///download?url=file:///etc/passwd") == nil)
    #expect(parse("expo-orbit:///download?url=javascript:alert(1)") == nil)
}

@Test func infersAndroidFromBundles() {
    #expect(parse("expo-orbit:///download?url=https://x.dev/app.aab")?.platform == .android)
    #expect(parse("expo-orbit:///download?url=https://x.dev/app.apks")?.platform == .android)
}

private func device(_ id: String, _ platform: Platform, state: DeviceState = .running, physical: Bool = false) -> Device {
    Device(id: id, name: id, platform: platform, osVersion: "1", state: state, isPhysical: physical)
}

private func request(_ file: String, platform: Platform? = nil) -> InstallRequest {
    InstallRequest(url: URL(string: "https://x.dev/\(file)")!, platform: platform)
}

@Test func anApkFitsEveryRunningAndroidDeviceAndNothingElse() {
    let devices = [device("e1", .android), device("e2", .android), device("p", .android, physical: true),
                   device("off", .android, state: .stopped), device("sim", .ios)]
    let build = request("app.apk", platform: .android)
    #expect(build.targets(among: devices).map(\.id) == ["e1", "e2", "p"])
}

@Test func aSimulatorBuildFitsSimulatorsAndAnIpaFitsPhones() {
    let devices = [device("sim1", .ios), device("sim2", .ios), device("phone", .ios, physical: true), device("emu", .android)]
    #expect(request("a.tar.gz", platform: .ios).targets(among: devices).map(\.id) == ["sim1", "sim2"])
    #expect(request("a.ipa", platform: .ios).targets(among: devices).map(\.id) == ["phone"])
}

@Test func aBuildOfNoKnownPlatformFitsEveryRunningDevice() {
    let devices = [device("e", .android), device("s", .ios), device("off", .ios, state: .stopped)]
    #expect(request("build.zip").targets(among: devices).map(\.id) == ["e", "s"])
}

@Test func onlyEmulatorsAndSimulatorsAreTickedAtFirst() {
    let devices = [device("e1", .android), device("e2", .android), device("phone", .android, physical: true)]
    let build = request("app.apk", platform: .android)
    #expect(build.preselected(among: devices) == ["e1", "e2"])
    #expect(build.targets(among: devices).count == 3)
}
