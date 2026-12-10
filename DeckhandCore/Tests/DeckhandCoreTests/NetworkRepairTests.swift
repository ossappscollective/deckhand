import Foundation
import Testing
@testable import DeckhandCore

private let pixel = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35",
                           state: .running, serial: "emulator-5554")
private let adb = "/sdk/platform-tools/adb -s emulator-5554"
private let probe = "\(adb) shell \(NetworkRepair.probe)"
private let scutil = "/usr/sbin/scutil --dns"

private let unknownHost = "ping: unknown host example.com\n"
private let answered = "PING example.com (93.184.215.14) 56(84) bytes of data.\n64 bytes from 93.184.215.14: icmp_seq=1 ttl=255 time=12.7 ms\n"

/// Answers each command with the next of its responses, and the last one for ever after: a network that is broken at
/// first and works once it is repaired.
private final class ScriptedRunner: ShellRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var queues: [String: [Result<String, ShellError>]]
    private(set) var commands: [String] = []

    init(_ queues: [String: [Result<String, ShellError>]]) { self.queues = queues }

    func run(_ executable: String, _ arguments: [String]) async throws -> String {
        let key = ([executable] + arguments).joined(separator: " ")
        let response: Result<String, ShellError>? = lock.withLock {
            commands.append(key)
            guard var queue = queues[key], let first = queue.first else { return nil }
            if queue.count > 1 { queue.removeFirst(); queues[key] = queue }
            return first
        }
        return try response?.get() ?? ""
    }

    func launchDetached(_ executable: String, _ arguments: [String], failureWindow: Duration) async throws {}
}

private let scutilOutput = """
DNS configuration

resolver #1
  nameserver[0] : 192.168.50.1
  if_index : 15 (en0)
  flags    : Request A records
resolver #2
  domain   : local
resolver #3
  nameserver[0] : fe80::1%en0
  nameserver[1] : 10.1.1.1
"""

@MainActor
private func makeModel(_ runner: any ShellRunner) -> NetworkViewModel {
    let model = NetworkViewModel(runner: runner, locateSDK: { AndroidSDK(root: "/sdk") })
    model.repairSettle = .zero
    return model
}

private func tools(_ runner: any ShellRunner) -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"))
}

@Test func aLookupThatFindsNoHostIsAStuckResolverAndOneThatCannotRouteIsNoNetwork() {
    #expect(NetworkRepair.health(fromProbe: unknownHost) == .dnsDown)
    #expect(NetworkRepair.health(fromProbe: "ping: bad address 'example.com'") == .dnsDown)
    #expect(NetworkRepair.health(fromProbe: "ping: connect: Network is unreachable") == .unreachable)
    #expect(NetworkRepair.health(fromProbe: answered) == .healthy)
    // a network that drops ping resolves the name, which is what matters here
    #expect(NetworkRepair.health(fromProbe: "PING example.com (93.184.215.14) 56(84) bytes of data.\n1 packets transmitted, 0 received, 100% packet loss") == .healthy)
}

@Test func theHostsDNSServersAreTheIPv4OnesInTheOrderTheMacAsksThem() {
    #expect(NetworkRepair.hostDNSServers(fromScutil: scutilOutput) == ["192.168.50.1", "10.1.1.1"])
    // a resolver on the Mac itself is reached at the address the emulator gives the Mac
    #expect(NetworkRepair.hostDNSServers(fromScutil: "resolver #1\n  nameserver[0] : 127.0.0.1\n") == ["10.0.2.2"])
    #expect(NetworkRepair.hostDNSServers(fromScutil: "").isEmpty)
}

@Test func theDNSRedirectHasAChainOfItsOwnAndAnythingButAnAddressFallsBack() {
    let script = NetworkRepair.redirectDNSScript(to: "192.168.50.1")
    #expect(script.contains("-A DECKHAND_DNS -p udp -j DNAT --to-destination 192.168.50.1:53"))
    #expect(script.contains("-A DECKHAND_DNS -p tcp -j DNAT --to-destination 192.168.50.1:53"))
    #expect(script.contains("-C OUTPUT -d 10.0.2.3 -p $p --dport 53 -j DECKHAND_DNS"))
    // what is run as root is never built from something that is not an address
    #expect(NetworkRepair.redirectDNSScript(to: "1.1.1.1; reboot").contains("--to-destination 8.8.8.8:53"))
    #expect(!NetworkRepair.redirectDNSScript(to: "1.1.1.1; reboot").contains("reboot"))
}

@Test func theHealthIsReadFromTheLookupEvenThoughPingFailsIt() async throws {
    let runner = MockShellRunner()
    runner.responses[probe] = .failure(ShellError(command: "adb", exitCode: 2, stderr: unknownHost))
    #expect(try await tools(runner).networkHealth(pixel) == .dnsDown)
    runner.responses[probe] = .success(answered)
    #expect(try await tools(runner).networkHealth(pixel) == .healthy)
}

@Test func theDNSIsRedirectedUnderSuAndAnImageWithoutSuIsToldSo() async throws {
    let runner = MockShellRunner()
    try await tools(runner).redirectDNS(pixel, to: "192.168.50.1")
    let command = try #require(runner.commands.last)
    #expect(command.hasPrefix("\(adb) shell su 0 sh -c '"))
    #expect(command.contains("--to-destination 192.168.50.1:53"))

    runner.responses[command] = .failure(ShellError(command: "adb", exitCode: 127, stderr: "/system/bin/sh: su: inaccessible or not found"))
    await #expect(throws: NetworkRepairError.needsRoot) { try await tools(runner).redirectDNS(pixel, to: "192.168.50.1") }
}

@Test func radiosAreSwitchedOffAndOnAgain() async throws {
    let runner = MockShellRunner()
    try await tools(runner).resetGuestNetwork(pixel)
    #expect(runner.commands == ["\(adb) shell cmd connectivity airplane-mode enable; sleep 2; cmd connectivity airplane-mode disable"])
}

@MainActor
@Test func aNetworkThatWorksShowsNothing() async {
    let runner = ScriptedRunner([probe: [.success(answered)]])
    let model = makeModel(runner)
    #expect(await model.checkEmulatorNetwork(pixel) == .healthy)
    #expect(model.bannerIssue(for: pixel) == nil)
}

@MainActor
@Test func aBrokenNetworkIsOnlyReportedWhenItIsStillBrokenAfterTheMacHadTimeToSettle() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost), .success(answered)]])
    let model = makeModel(runner)
    #expect(await model.checkEmulatorNetwork(pixel, confirmAfter: .zero) == .healthy)
    #expect(model.bannerIssue(for: pixel) == nil)

    let stuck = ScriptedRunner([probe: [.success(unknownHost)]])
    let second = makeModel(stuck)
    #expect(await second.checkEmulatorNetwork(pixel, confirmAfter: .zero) == .dnsDown)
    #expect(second.bannerIssue(for: pixel) == .broken(.dnsDown))
}

@MainActor
@Test func aClosedBannerStaysClosedUntilTheNetworkWorksAndBreaksAgain() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost), .success(unknownHost), .success(answered), .success(unknownHost)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    model.dismissEmulatorIssue(pixel)
    #expect(model.bannerIssue(for: pixel) == nil)
    await model.checkEmulatorNetwork(pixel)
    #expect(model.bannerIssue(for: pixel) == nil)
    await model.checkEmulatorNetwork(pixel)       // works again
    await model.checkEmulatorNetwork(pixel)       // and breaks once more
    #expect(model.bannerIssue(for: pixel) == .broken(.dnsDown))
}

@MainActor
@Test func aStoppedEmulatorOrOneCutOnPurposeIsNotChecked() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost)]])
    let model = makeModel(runner)
    let stopped = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .stopped)
    #expect(await model.checkEmulatorNetwork(stopped) == nil)
    let phone = Device(id: "R5", name: "Galaxy", platform: .android, osVersion: "14", state: .running, serial: "R5", isPhysical: true)
    #expect(await model.checkEmulatorNetwork(phone) == nil)
    await model.setConditions(.offlineProfile, for: pixel)
    #expect(await model.checkEmulatorNetwork(pixel) == nil)
    #expect(!runner.commands.contains(probe))
}

@MainActor
@Test func stuckNamesAreSentToTheMacsDNSAndTheNetworkIsTriedAgain() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost), .success(answered)], scutil: [.success(scutilOutput)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel)
    #expect(report == "The network of Pixel_8 is back.")
    #expect(model.bannerIssue(for: pixel) == nil)
    #expect(runner.commands.contains { $0.hasPrefix("\(adb) shell su 0 sh -c ") && $0.contains("--to-destination 192.168.50.1:53") })
}

@MainActor
@Test func aNetworkThatGivesNothingHasItsRadiosToggled() async {
    let runner = ScriptedRunner([probe: [.success("ping: connect: Network is unreachable"), .success(answered)]])
    let model = makeModel(runner)
    #expect(await model.repairEmulatorNetwork(pixel) == "The network of Pixel_8 is back.")
    #expect(runner.commands.contains("\(adb) shell cmd connectivity airplane-mode enable; sleep 2; cmd connectivity airplane-mode disable"))
}

@MainActor
@Test func anImageWithoutRootIsLeftToARestart() async {
    let su = "\(adb) shell su 0 sh -c " + RemoteShell.quote(NetworkRepair.redirectDNSScript(to: "192.168.50.1"))
    let runner = ScriptedRunner([probe: [.success(unknownHost)], scutil: [.success(scutilOutput)],
                                 su: [.failure(ShellError(command: "adb", exitCode: 127, stderr: "su: inaccessible or not found"))]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel)
    #expect(report.contains("Restarting it"))
    #expect(model.bannerIssue(for: pixel) == .needsRestart(report))
}

@MainActor
@Test func aRepairThatChangesNothingIsLeftToARestart() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost)], scutil: [.success(scutilOutput)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel)
    #expect(report.contains("did not bring the network of Pixel_8 back"))
    #expect(model.bannerIssue(for: pixel) == .needsRestart(report))
}

@MainActor
@Test func repairingANetworkThatWorksChangesNothing() async {
    let runner = ScriptedRunner([probe: [.success(answered)]])
    let model = makeModel(runner)
    #expect(await model.repairEmulatorNetwork(pixel) == "The network of Pixel_8 works.")
    #expect(!runner.commands.contains { $0.contains("su 0") || $0.contains("airplane-mode") })
}

@MainActor
@Test func anEmulatorThatStopsForgetsWhatWasWrongWithIt() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    #expect(model.bannerIssue(for: pixel) != nil)
    await model.deviceListChanged([])
    #expect(model.bannerIssue(for: pixel) == nil)
}

@Test func theProbeEndsWellWhenTheLookupFails() async throws {
    // adb shell exits with the status of the command, and the failed lookup of a stuck resolver is the answer
    let directory = NSTemporaryDirectory() + "dh-probe-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let stub = directory + "/ping"
    try "#!/bin/sh\necho 'ping: unknown host example.com'\nexit 2\n".write(toFile: stub, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
    let output = try await ProcessShellRunner().run("/bin/sh", ["-c", "PATH=\(directory):$PATH; \(NetworkRepair.probe)"])
    #expect(NetworkRepair.health(fromProbe: output) == .dnsDown)
}
