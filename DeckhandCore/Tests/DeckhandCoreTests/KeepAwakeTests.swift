import Foundation
import Testing
@testable import DeckhandCore

/// A clock that only moves when something sleeps, and counts what was done in it.
private final class Scene: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: TimeInterval = 0
    private var pings: [TimeInterval] = []
    private var answers: [Bool]

    /// `answers` is what each ping says in turn; the last one goes on being said.
    init(answers: [Bool] = [true]) { self.answers = answers }

    let start = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { start.addingTimeInterval(elapsed) } }
    var pingTimes: [TimeInterval] { lock.withLock { pings } }

    func sleep(_ duration: Duration) {
        lock.withLock { elapsed += Double(duration.components.seconds) }
    }

    func ping() -> Bool {
        lock.withLock {
            pings.append(elapsed)
            return answers.count > 1 ? answers.removeFirst() : (answers.first ?? true)
        }
    }

    /// A keeper whose sleeping is this scene's clock moving.
    func keeper() -> KeepAwake {
        KeepAwake(sleep: { self.sleep($0) }, now: { self.now })
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

@Suite("KeepAwake")
struct KeepAwakeTests {
    @Test func pressesAtOnceAndThenEveryIntervalUntilTheTimeIsUp() async {
        let scene = Scene()
        let awake = scene.keeper()

        let hold = await awake.start("phone", every: .seconds(20), for: .seconds(70)) { scene.ping() }
        await awake.settled("phone")

        #expect(hold?.interval == .seconds(20))
        #expect(scene.pingTimes == [0, 20, 40, 60])
        #expect(await awake.hold(for: "phone") == nil)
    }

    @Test func saysUntilWhenItHoldsAndNothingOnceItEnded() async {
        let scene = Scene()
        let awake = scene.keeper()

        let hold = await awake.start("phone", every: .seconds(20), for: .seconds(70)) { scene.ping() }

        #expect(hold?.until == scene.start.addingTimeInterval(70))
    }

    @Test func holdsNothingWhenTheFirstPressIsNotTaken() async {
        let scene = Scene(answers: [false])
        let awake = scene.keeper()

        let hold = await awake.start("phone", every: .seconds(20), for: .seconds(70)) { scene.ping() }

        #expect(hold == nil)
        #expect(scene.pingTimes == [0])
        #expect(await awake.hold(for: "phone") == nil)
    }

    @Test func givesUpAfterThreePressesInARowThatThePhoneDoesNotTake() async {
        let scene = Scene(answers: [true, true, false, false, true, false, false, false, true])
        let awake = scene.keeper()

        _ = await awake.start("phone", every: .seconds(20), for: .seconds(3600)) { scene.ping() }
        await awake.settled("phone")

        // taken, taken, two missed and one taken (the count starts again), then three missed
        #expect(scene.pingTimes.count == 8)
        #expect(await awake.hold(for: "phone") == nil)
    }

    @Test func tellsWhenItEndedByItselfButNotWhenItWasStopped() async {
        let scene = Scene()
        let ended = Counter()
        let awake = scene.keeper()

        _ = await awake.start("done", every: .seconds(20), for: .seconds(50)) { scene.ping() } onEnd: { ended.add() }
        await awake.settled("done")
        let slow = KeepAwake(sleep: { _ in try await Task.sleep(for: .seconds(30)) }, now: { scene.now })
        _ = await slow.start("stopped", every: .seconds(20), for: .seconds(50)) { scene.ping() } onEnd: { ended.add() }
        await slow.stop("stopped")
        try? await Task.sleep(for: .milliseconds(50))

        #expect(ended.count == 1)
    }

    @Test func endsWhenAskedAndPressesNoMore() async {
        let scene = Scene()
        let awake = KeepAwake(sleep: { _ in try await Task.sleep(for: .seconds(30)) }, now: { scene.now })

        _ = await awake.start("phone", every: .seconds(20), for: .seconds(3600)) { scene.ping() }
        #expect(await awake.hold(for: "phone") != nil)
        await awake.stop("phone")

        #expect(await awake.hold(for: "phone") == nil)
        #expect(scene.pingTimes == [0])
    }

    @Test func aSecondStartForTheSamePhoneTakesTheFirstOnesPlace() async {
        let scene = Scene()
        let awake = KeepAwake(sleep: { _ in try await Task.sleep(for: .seconds(30)) }, now: { scene.now })

        _ = await awake.start("phone", every: .seconds(20), for: .seconds(100)) { scene.ping() }
        let second = await awake.start("phone", every: .seconds(5), for: .seconds(900)) { scene.ping() }

        #expect(await awake.hold(for: "phone") == second)
        #expect(second?.interval == .seconds(5))
        await awake.stop("phone")
    }

    @Test func keepsEachPhoneApart() async {
        let scene = Scene()
        let awake = KeepAwake(sleep: { _ in try await Task.sleep(for: .seconds(30)) }, now: { scene.now })

        _ = await awake.start("a", every: .seconds(20), for: .seconds(100)) { scene.ping() }
        _ = await awake.start("b", every: .seconds(20), for: .seconds(100)) { scene.ping() }
        await awake.stop("a")

        #expect(await awake.hold(for: "a") == nil)
        #expect(await awake.hold(for: "b") != nil)
        await awake.stop("b")
    }
}

@Suite("KeepAwakeSetting")
struct KeepAwakeSettingTests {
    @Test func pressesEveryTwentySecondsAndHoldsHalfAnHourUntilTold() {
        #expect(KeepAwakeSetting.interval(stored: nil) == .seconds(20))
        #expect(KeepAwakeSetting.duration(stored: nil) == .seconds(30 * 60))
    }

    @Test func takesWhatWasStoredWithinWhatIsSensible() {
        #expect(KeepAwakeSetting.interval(stored: 45) == .seconds(45))
        // under five seconds is a flood, over five minutes the phone has locked in between
        #expect(KeepAwakeSetting.interval(stored: 1) == .seconds(5))
        #expect(KeepAwakeSetting.interval(stored: 9_999) == .seconds(300))
        #expect(KeepAwakeSetting.interval(stored: 0) == .seconds(20))
        #expect(KeepAwakeSetting.duration(stored: 90) == .seconds(90 * 60))
        #expect(KeepAwakeSetting.duration(stored: 0) == .seconds(30 * 60))
        #expect(KeepAwakeSetting.duration(stored: 100_000) == .seconds(24 * 60 * 60))
    }
}

@MainActor
@Suite("Keeping an iPhone awake")
struct KeepAwakeToolTests {
    private let phone = Device(id: "P", name: "Valentin's iPhone", platform: .ios, osVersion: "iOS 27", state: .running, isPhysical: true)
    private let simulator = Device(id: "S", name: "iPhone 17", platform: .ios, osVersion: "iOS 27", state: .running)

    /// A model whose presses are counted instead of sent, and whose time is a clock that moves when slept.
    private func model(taking: Bool = true, presses: Counter = Counter(), baguette: String? = "/usr/local/bin/baguette",
                       keeper: KeepAwake? = nil) -> DeviceToolsViewModel {
        DeviceToolsViewModel(
            runner: MockShellRunner(), locateBaguette: { baguette },
            keepAwake: keeper ?? KeepAwake(sleep: { _ in try await Task.sleep(for: .seconds(60)) }),
            keepAwakeInterval: { .seconds(20) }, keepAwakeDuration: { .seconds(1800) },
            press: { _, key in presses.add(); return taking && key == "ShiftLeft" }, locateSDK: { nil })
    }

    @Test func isForAPhoneAndForNothingElse() {
        let tool = DeviceTool.keepAwake(enabled: true, minutes: nil)

        #expect(tool.isSupported(for: phone))
        #expect(!tool.isSupported(for: simulator))
        #expect(!tool.isSupported(on: .ios) && !tool.isSupported(on: .android))
    }

    @Test func pressesShiftAtOnceAndSaysUntilWhen() async {
        let presses = Counter()
        let model = model(presses: presses)

        await model.perform(.keepAwake(enabled: true, minutes: nil), on: phone)

        #expect(presses.count == 1)
        #expect(model.message(for: phone)?.isError == false)
        #expect(model.message(for: phone)?.text.contains("awake") == true)
        #expect(model.isKeepingAwake(phone))
        await model.perform(.keepAwake(enabled: false, minutes: nil), on: phone)
    }

    @Test func stopsWhenToldTo() async {
        let model = model()
        await model.perform(.keepAwake(enabled: true, minutes: nil), on: phone)

        await model.perform(.keepAwake(enabled: false, minutes: nil), on: phone)

        #expect(!model.isKeepingAwake(phone))
        #expect(model.message(for: phone)?.text == "\(phone.name) may lock again")
    }

    @Test func takesTheMinutesAnAssistantAsksFor() async {
        let model = model()

        await model.perform(.keepAwake(enabled: true, minutes: 5), on: phone)

        let until = model.keepingAwakeUntil(phone)
        #expect(until != nil)
        #expect((until?.timeIntervalSinceNow ?? 0) < 5 * 60 + 1)
        #expect((until?.timeIntervalSinceNow ?? 0) > 5 * 60 - 30)
        await model.perform(.keepAwake(enabled: false, minutes: nil), on: phone)
    }

    @Test func saysWhatIsMissingWhenBaguetteIsNotThere() async {
        let model = model(baguette: nil)

        await model.perform(.keepAwake(enabled: true, minutes: nil), on: phone)

        #expect(model.message(for: phone)?.isError == true)
        #expect(model.message(for: phone)?.missingTool == .baguette)
        #expect(!model.isKeepingAwake(phone))
    }

    @Test func saysSoWhenThePhoneDoesNotTakeTheKey() async {
        let model = model(taking: false)

        await model.perform(.keepAwake(enabled: true, minutes: nil), on: phone)

        #expect(model.message(for: phone)?.isError == true)
        #expect(model.message(for: phone)?.text.contains("Baguette") == true)
        #expect(!model.isKeepingAwake(phone))
    }
}
