import Foundation
import Testing
@testable import DeckhandCore

/// A `baguette` whose first process refuses everything, as one does that was started for a boot of the simulator that is over.
private func makeStaleThenGoodBaguette(in directory: String) throws -> (path: String, launches: String) {
    let launches = directory + "/launches"
    let script = directory + "/baguette"
    try """
    #!/bin/sh
    [ -n "$DECKHAND_PROBE" ] && exit 0
    echo x >> "\(launches)"
    stale=$([ "$(wc -l < "\(launches)")" -le 1 ] && echo yes)
    while IFS= read -r line; do
      if [ -n "$stale" ]; then echo '{"ok":false}'; else echo '{"ok":true}'; fi
    done
    """.write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    try waitUntilItCanBeRun(script)
    return (script, launches)
}

/// A process that another test forks while the script is open for writing keeps that descriptor until it execs, and running the
/// script then fails with "text file busy": the fake would not start and the test would see no launch. Probe until it runs.
private func waitUntilItCanBeRun(_ script: String) throws {
    for _ in 0..<100 {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: script)
        probe.environment = ["DECKHAND_PROBE": "1"]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = FileHandle.nullDevice
        if (try? probe.run()) != nil {
            probe.waitUntilExit()
            return
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    throw CocoaError(.fileWriteUnknown)
}

private func afterAStaleProcess(_ gesture: (DeviceInput, Device) async throws -> Void) async throws {
    let directory = NSTemporaryDirectory() + "bb-input-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fake = try makeStaleThenGoodBaguette(in: directory)
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl spawn U notifyutil -g com.apple.coredevice.dtuhidd.active"] =
        .success("com.apple.coredevice.dtuhidd.active 0\n")
    let device = Device(id: "U", name: "iPhone", platform: .ios, osVersion: "27.0", state: .running)
    let screen = DeviceScreen(runner: runner, locateSDK: { nil })
    screen.geometry.remember(ScreenSize(width: 1206, height: 2622), of: device)
    let input = DeviceInput(runner: runner, screen: screen, locateBaguette: { fake.path }, locateSDK: { nil })
    defer { input.stop() }

    try await gesture(input, device)
    try await gesture(input, device)   // and the fresh process is the one kept

    let started = (try String(contentsOfFile: fake.launches, encoding: .utf8)).split(whereSeparator: \.isNewline).count
    #expect(started == 2)
}

@Test func aTapOnASimulatorWhoseInputProcessWentStaleIsSentAgainOnAFreshOne() async throws {
    try await afterAStaleProcess { input, device in try await input.tap(device, x: 100, y: 300) }
}

@Test func aSwipeOnASimulatorWhoseInputProcessWentStaleIsSentAgainOnAFreshOne() async throws {
    try await afterAStaleProcess { input, device in
        try await input.swipe(device, from: (100, 300), to: (100, 900), duration: .milliseconds(100))
    }
}

@Test func textOnASimulatorWhoseInputProcessWentStaleIsSentAgainOnAFreshOne() async throws {
    try await afterAStaleProcess { input, device in try await input.type(device, text: "hello") }
}

@Test func aKeyOnASimulatorWhoseInputProcessWentStaleIsSentAgainOnAFreshOne() async throws {
    try await afterAStaleProcess { input, device in try await input.press(device, key: .enter) }
}
