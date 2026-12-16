import Testing
@testable import DeckhandCore

private func locator(override: String?, env: [String: String], valid: Set<String>) -> SDKLocator {
    SDKLocator(override: override, environment: env, home: "/Users/test") { path in
        valid.contains(path)
    }
}

private func binaries(_ root: String) -> Set<String> {
    ["\(root)/emulator/emulator", "\(root)/platform-tools/adb"]
}

@Test func overrideWinsOverEnvironment() {
    let sdk = locator(override: "/custom/sdk",
                      env: ["ANDROID_HOME": "/env/sdk"],
                      valid: binaries("/custom/sdk").union(binaries("/env/sdk"))).locate()
    #expect(sdk?.emulatorPath == "/custom/sdk/emulator/emulator")
}

@Test func androidHomeWinsOverSdkRoot() {
    let sdk = locator(override: nil,
                      env: ["ANDROID_HOME": "/home/sdk", "ANDROID_SDK_ROOT": "/root/sdk"],
                      valid: binaries("/home/sdk").union(binaries("/root/sdk"))).locate()
    #expect(sdk?.adbPath == "/home/sdk/platform-tools/adb")
}

@Test func fallsBackToDefaultLocation() {
    let sdk = locator(override: nil, env: [:],
                      valid: binaries("/Users/test/Library/Android/sdk")).locate()
    #expect(sdk?.emulatorPath == "/Users/test/Library/Android/sdk/emulator/emulator")
}

@Test func skipsCandidateMissingBinaries() {
    let sdk = locator(override: "/broken/sdk", env: [:],
                      valid: binaries("/Users/test/Library/Android/sdk")).locate()
    #expect(sdk?.adbPath == "/Users/test/Library/Android/sdk/platform-tools/adb")
}

@Test func returnsNilWhenNothingFound() {
    #expect(locator(override: nil, env: [:], valid: []).locate() == nil)
}

@Test func ignoresEmptyOverride() {
    let sdk = locator(override: "", env: [:],
                      valid: binaries("/Users/test/Library/Android/sdk")).locate()
    #expect(sdk != nil)
}

// MARK: Phones only (adb, no emulator)

@Test func anSdkWithAdbAndNoEmulatorIsAnSdk() {
    let sdk = locator(override: "/opt/homebrew/Caskroom/android-platform-tools/37.0.3", env: [:],
                      valid: ["/opt/homebrew/Caskroom/android-platform-tools/37.0.3/platform-tools/adb"]).locate()
    #expect(sdk?.adbPath == "/opt/homebrew/Caskroom/android-platform-tools/37.0.3/platform-tools/adb")
}

@Test func theChosenFolderMayBePlatformToolsItself() {
    let sdk = locator(override: "/opt/pt/platform-tools/", env: [:], valid: ["/opt/pt/platform-tools/adb"]).locate()
    #expect(sdk?.root == "/opt/pt")
}

@Test func anAdbOnThePathIsFoundByWhereItLives() {
    let finder = SDKLocator(override: nil, environment: ["PATH": "/usr/bin:/opt/homebrew/bin"], home: "/Users/test",
                            isExecutable: { $0 == "/opt/homebrew/bin/adb" || $0 == "/opt/homebrew/Caskroom/android-platform-tools/37.0.3/platform-tools/adb" },
                            resolveLinks: { $0 == "/opt/homebrew/bin/adb" ? "/opt/homebrew/Caskroom/android-platform-tools/37.0.3/platform-tools/adb" : $0 })
    #expect(finder.locate()?.root == "/opt/homebrew/Caskroom/android-platform-tools/37.0.3")
}

@Test func anAdbThatIsNotInAPlatformToolsFolderIsNotGuessedAt() {
    let finder = SDKLocator(override: nil, environment: ["PATH": "/usr/local/bin"], home: "/Users/test",
                            isExecutable: { $0 == "/usr/local/bin/adb" }, resolveLinks: { $0 })
    #expect(finder.locate() == nil)
}

@Test func theSettingsAndTheEnvironmentComeBeforeThePath() {
    let finder = SDKLocator(override: "/mine", environment: ["PATH": "/opt/homebrew/bin"], home: "/Users/test",
                            isExecutable: { $0 == "/mine/platform-tools/adb" || $0 == "/opt/homebrew/bin/adb" },
                            resolveLinks: { _ in "/other/platform-tools/adb" })
    #expect(finder.locate()?.root == "/mine")
}
