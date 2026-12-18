import Foundation
import Testing
@testable import DeckhandCore

private let emulator = Device(id: "Medium_Phone_2", name: "Medium_Phone_2", platform: .android, osVersion: "API 37", state: .running,
                              serial: "emulator-5554")

@Test func aDeviceIsKnownByItsNameAndIdentifierBeforeItIsAskedAnything() {
    let entries = DeviceInfoReader.basics(of: emulator)
    #expect(entries.first == DeviceInfo.Entry("Name", "Medium_Phone_2"))
    #expect(DeviceInfo(entries: entries).value(of: "Serial") == "emulator-5554")
    #expect(DeviceInfo(entries: entries).value(of: "Console port") == "5554")
    #expect(DeviceInfo(entries: entries).value(of: "Kind") == "Android emulator")
}

@Test func aPhoneHasNoConsolePort() {
    let phone = Device(id: "R5", name: "Galaxy", platform: .android, osVersion: "14", state: .running, serial: "R5", isPhysical: true)
    let info = DeviceInfo(entries: DeviceInfoReader.basics(of: phone))
    #expect(info.value(of: "Console port") == nil)
    #expect(info.value(of: "Kind") == "Android phone")
}

@Test func theAnswerOfAnAndroidDeviceBecomesReadableLines() {
    let output = """
    ro.product.manufacturer=Google
    ro.product.model=sdk_gphone64_arm64
    ro.build.version.release=17
    ro.build.version.sdk=37
    ro.product.cpu.abi=arm64-v8a
    ro.boot.qemu.avd_name=Medium_Phone_2
    ro.build.version.security_patch=
    wm_size=Physical size: 1080x2400
    wm_density=Physical density: 420
    """
    let info = DeviceInfo(entries: DeviceInfoReader.androidEntries(fromProperties: output))
    #expect(info.value(of: "Model") == "Google sdk_gphone64_arm64")
    #expect(info.value(of: "Android") == "17 (API 37)")
    #expect(info.value(of: "Screen") == "1080×2400, 420 dpi")
    #expect(info.value(of: "AVD") == "Medium_Phone_2")
    #expect(info.value(of: "Security patch") == nil)
}

@Test func aSimulatorsTypeRuntimeAndDataFolderComeFromTheList() {
    let json = """
    {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
      {"udid": "OTHER", "name": "x"},
      {"udid": "U", "name": "iPhone 17 Pro", "dataPath": "/Users/me/Library/Developer/CoreSimulator/Devices/U/data",
       "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", "lastBootedAt": "2026-12-18T09:37:47Z"}]}}
    """
    let info = DeviceInfo(entries: DeviceInfoReader.simulatorEntries(fromList: json, udid: "U"))
    #expect(info.value(of: "Device type") == "iPhone 17 Pro")
    #expect(info.value(of: "Runtime") == "iOS 27.0")
    #expect(info.value(of: "Data folder") == "/Users/me/Library/Developer/CoreSimulator/Devices/U/data")
    #expect(DeviceInfoReader.simulatorEntries(fromList: json, udid: "missing").isEmpty)
}

@Test func theInfoIsCopiedAsOneLinePerEntry() {
    let info = DeviceInfo(entries: [.init("Name", "Pixel_8"), .init("Serial", "emulator-5554")])
    #expect(info.text == "Name: Pixel_8\nSerial: emulator-5554")
}

@Test func aRunningAndroidDeviceIsAskedForItsPropertiesInOneCall() async {
    let runner = MockShellRunner()
    runner.responses["/sdk/platform-tools/adb -s emulator-5554 shell \(DeviceInfoReader.androidScript)"] =
        .success("ro.product.model=Pixel\nwm_size=Physical size: 1080x1920\n")
    let reader = DeviceInfoReader(runner: runner, locateSDK: { AndroidSDK(root: "/sdk") })
    let info = await reader.read(emulator)
    #expect(info.value(of: "Model") == "Pixel")
    #expect(info.value(of: "Screen") == "1080×1920")
    #expect(runner.commands.count == 1)
}
