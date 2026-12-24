import Foundation
import Synchronization
import Testing
@testable import DeckhandCore

@MainActor
private final class FakeFinder: DriveFinderOpening {
    var opened: [URL] = []
    var revealed: [URL] = []
    func open(_ url: URL) { opened.append(url) }
    func reveal(_ url: URL) { revealed.append(url) }
}

@MainActor
private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<600 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
private struct Setup {
    let rig = DriveRig()
    let finder = FakeFinder()
    let model: DriveViewModel
    let saved = SavedSettings()
    let device = androidDevice("emulator-5554", name: "Pixel 8")

    init(settings: DriveSettings = DriveSettings()) {
        let saved = saved
        model = DriveViewModel(service: rig.service, settings: settings, finder: finder, pollInterval: .zero) { saved.add($0) }
        model.start()
    }
}

private final class SavedSettings: Sendable {
    private let items = Mutex<[DriveSettings]>([])
    func add(_ settings: DriveSettings) { items.withLock { $0.append(settings) } }
    var all: [DriveSettings] { items.withLock { $0 } }
}

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct DriveViewModelTests {
    @Test func theStatusFollowsTheService() async {
        let setup = Setup()
        #expect(setup.model.status(for: setup.device) == DriveStatus())
        await setup.model.mount(setup.device)
        let point = URL(fileURLWithPath: "/Volumes/Pixel 8", isDirectory: true)
        #expect(await waitUntil { setup.model.status(for: setup.device).drive == .mounted(point) })
        #expect(setup.model.status(for: setup.device).mountPoint == point)
        #expect(setup.model.status(forSerial: "emulator-5554").drive.isMounted)

        await setup.model.unmount(setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).drive == .off })
        #expect(setup.model.status(for: setup.device).mountPoint == nil)
    }

    @Test func aFailureIsShownAsTheError() async {
        let setup = Setup()
        setup.rig.runner.mode = .fail("Operation not permitted")
        await setup.model.mount(setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).driveNotice == "Operation not permitted" })
        #expect(setup.model.status(for: setup.device).drive == .failed("Operation not permitted"))
    }

    @Test func theFinderLocationIsToggled() async {
        let setup = Setup()
        await setup.model.setFinderLocation(true, for: setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).finderLocation })
        await setup.model.setFinderLocation(false, for: setup.device)
        #expect(await waitUntil { !setup.model.status(for: setup.device).finderLocation })
        #expect(setup.rig.providers.serials.isEmpty)
    }

    @Test func openInFinderOpensTheDriveOrTheLocation() async {
        let setup = Setup()
        await setup.model.openInFinder(serial: "emulator-5554")
        #expect(setup.finder.opened.isEmpty)

        await setup.model.setFinderLocation(true, for: setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).finderLocation })
        await setup.model.openInFinder(serial: "emulator-5554")
        #expect(setup.finder.opened.map(\.lastPathComponent) == ["Deckhand-emulator-5554"])

        await setup.model.mount(setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).drive.isMounted })
        await setup.model.openInFinder(serial: "emulator-5554")
        #expect(setup.finder.opened.last?.path == "/Volumes/Pixel 8")
    }

    @Test func theMountPointIsRevealed() async {
        let setup = Setup()
        setup.model.revealMountPoint(serial: "emulator-5554")
        #expect(setup.finder.revealed.isEmpty)
        await setup.model.mount(setup.device)
        #expect(await waitUntil { setup.model.status(for: setup.device).mountPoint != nil })
        setup.model.revealMountPoint(serial: "emulator-5554")
        #expect(setup.finder.revealed.map(\.path) == ["/Volumes/Pixel 8"])
    }

    @Test func aDeviceThatGoesAwayIsUnmountedThroughTheModel() async {
        let setup = Setup()
        await setup.model.mount(setup.device)
        await setup.model.devicesChanged([])
        #expect(await waitUntil { setup.model.status(for: setup.device).drive == .off })
        #expect(setup.model.status(for: setup.device).driveNotice?.contains("disconnected") == true)
    }

    @Test func aChangedSettingIsSaved() {
        let setup = Setup()
        setup.model.settings.readOnly = true
        setup.model.settings.readOnly = true   // no change, no save
        setup.model.settings.thumbnails = .skip
        #expect(setup.saved.all.count == 2)
        #expect(setup.saved.all.last == DriveSettings(readOnly: true, thumbnails: .skip))
    }

    @Test func onlyARunningAndroidDeviceIsSupported() {
        let setup = Setup()
        #expect(setup.model.isSupported(androidDevice("a", name: "A")))
        #expect(!setup.model.isSupported(androidDevice("a", name: "A", state: .stopped)))
        #expect(!setup.model.isSupported(Device(id: "ios", name: "iPhone", platform: .ios, osVersion: "27", state: .running)))
    }

    @Test func pendingWritesAreLookedAtWhileADriveIsMounted() async {
        let rig = DriveRig()
        rig.backend.configureServers(pending: 2)
        let model = DriveViewModel(service: rig.service, settings: DriveSettings(), finder: FakeFinder(), pollInterval: .milliseconds(10)) { _ in }
        model.start()
        model.start()   // twice is harmless
        let device = androidDevice("emulator-5554", name: "Pixel 8")
        await model.mount(device)
        #expect(await waitUntil { model.status(for: device).pendingWrites == 2 })
    }
}
