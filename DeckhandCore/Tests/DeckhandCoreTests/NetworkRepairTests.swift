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
    model.wifiSettle = .zero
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
    #expect(script.contains("-I OUTPUT -d 10.0.2.3 -p $p --dport 53 -j DECKHAND_DNS"))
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

/// Runs the script that Repair sends to the device against an `iptables` that remembers its chains the way the device's
/// does, which fails to make a chain that exists. The tests that read the commands from a mock cannot tell that a script
/// stops at its first failing step; running it can.
private func runRedirect(to server: String, in directory: URL) throws -> (status: Int32, rules: [String], jumps: [String]) {
    let fake = directory.appendingPathComponent("iptables")
    if !FileManager.default.fileExists(atPath: fake.path) {
        let source = """
        #!/bin/sh
        shift 2
        op="$1"; shift
        case "$op" in
          -N) [ -e "$STATE/chain" ] && { echo "iptables: Chain already exists." >&2; exit 1; }; : > "$STATE/chain"; : > "$STATE/rules" ;;
          -F) : > "$STATE/rules" ;;
          -A) echo "$*" >> "$STATE/rules" ;;
          -I) echo "$*" >> "$STATE/jumps" ;;
          -D) grep -qxF -- "$*" "$STATE/jumps" 2>/dev/null || exit 1
              awk -v line="$*" '$0 == line && !gone { gone = 1; next } { print }' "$STATE/jumps" > "$STATE/jumps.new" && mv "$STATE/jumps.new" "$STATE/jumps" ;;
        esac
        """
        try source.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", NetworkRepair.redirectDNSScript(to: server)]
    process.environment = ["PATH": "\(directory.path):/usr/bin:/bin", "STATE": directory.path]
    try process.run()
    process.waitUntilExit()
    func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    return (process.terminationStatus, lines("rules"), lines("jumps"))
}

@Test func repairingAgainChangesTheServerInsteadOfFailingOnTheChainThatExists() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("redirect-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = try runRedirect(to: "192.168.1.1", in: directory)
    #expect(first.status == 0)
    #expect(first.rules.count == 2 && first.rules.allSatisfy { $0.hasSuffix("--to-destination 192.168.1.1:53") })
    #expect(first.jumps.count == 2)

    // the Mac changed network, and with it its DNS server
    let second = try runRedirect(to: "192.168.50.1", in: directory)
    #expect(second.status == 0)
    #expect(second.rules.count == 2 && second.rules.allSatisfy { $0.hasSuffix("--to-destination 192.168.50.1:53") })
    // and no second jump to the chain
    #expect(second.jumps.count == 2)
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
@Test func aDNSServerThatDoesNotAnswerIsReplacedByTheNext() async {
    // the lookup fails before the repair and after the first server, and works after the second
    let runner = ScriptedRunner([probe: [.success(unknownHost), .success(unknownHost), .success(answered)], scutil: [.success(scutilOutput)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel)
    #expect(report == "The network of Pixel_8 is back. Its lookups go to 10.1.1.1, as your Mac's own DNS did not answer it.")
    #expect(model.bannerIssue(for: pixel) == nil)
    #expect(runner.commands.filter { $0.contains("su 0 sh -c") }.count == 2)
}

@MainActor
@Test func publicServersAreTriedAfterTheMacsOwn() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost)], scutil: [.success("")]])
    let model = makeModel(runner)
    _ = await model.repairEmulatorNetwork(pixel)
    let tried = runner.commands.filter { $0.contains("su 0 sh -c") }
    #expect(tried.count == 2)
    #expect(tried[0].contains("8.8.8.8:53") && tried[1].contains("1.1.1.1:53"))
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

private let wifiCycle = "\(adb) shell svc wifi disable; sleep 2; svc wifi enable"
private let wifiStatusCommand = "\(adb) shell cmd wifi status"
private let wifiStatus = """
Wifi is enabled
Wifi scanning is only available when wifi is enabled
==== Primary ClientModeManager instance ====
Wifi is connected to "AndroidWifi"
WifiInfo: SSID: "AndroidWifi"
"""

@Test func theWifiLineOfTheGuestsStatusIsTheOneThatSaysWhetherItJoinedANetwork() {
    #expect(NetworkRepair.wifiLine(fromStatus: wifiStatus) == "Wifi is connected to \"AndroidWifi\"")
    #expect(NetworkRepair.wifiLine(fromStatus: "Wifi is enabled\n==== Primary ClientModeManager instance ====\nWifi is not connected\n") == "Wifi is not connected")
    #expect(NetworkRepair.wifiLine(fromStatus: "Wifi is disabled\n") == "Wifi is disabled")
    #expect(NetworkRepair.wifiLine(fromStatus: "") == nil)
}

@MainActor
@Test func aForcedRepairSwitchesTheWifiOffAndOnEvenWhenTheLookupWorks() async {
    // mobile data answers the lookup while the Wi-Fi never joined its network
    let runner = ScriptedRunner([probe: [.success(answered)], wifiStatusCommand: [.success(wifiStatus)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel, force: true)
    #expect(report == "The Wi-Fi and the network of Pixel_8 were switched off and on, and it has internet. Wifi is connected to \"AndroidWifi\".")
    #expect(runner.commands.contains(wifiCycle))
    #expect(!runner.commands.contains { $0.contains("su 0") || $0.contains("airplane-mode") })
    #expect(model.bannerIssue(for: pixel) == nil)
}

@MainActor
@Test func aRepairThatIsNotForcedLeavesTheWifiAlone() async {
    let runner = ScriptedRunner([probe: [.success(answered)]])
    let model = makeModel(runner)
    _ = await model.repairEmulatorNetwork(pixel)
    #expect(!runner.commands.contains(wifiCycle))
}

@MainActor
@Test func aForcedRepairOfAStuckResolverPutsTheDNSRightAndThenTheWifi() async {
    let runner = ScriptedRunner([probe: [.success(unknownHost), .success(answered), .success(answered)],
                                 scutil: [.success(scutilOutput)], wifiStatusCommand: [.success(wifiStatus)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel, force: true)
    #expect(report.hasPrefix("The Wi-Fi and the network of Pixel_8 were switched off and on"))
    #expect(runner.commands.contains { $0.contains("su 0 sh -c") })
    #expect(runner.commands.contains(wifiCycle))
}

@Test func theMacsDNSServersKeepTheLoopbackForTheEmulatorItselfAndTheGuestAliasForTheGuest() {
    let output = "resolver #1\n  nameserver[0] : 127.0.0.1\n  nameserver[1] : 9.9.9.9\n"
    #expect(NetworkRepair.macDNSServers(fromScutil: output) == ["127.0.0.1", "9.9.9.9"])
    #expect(NetworkRepair.hostDNSServers(fromScutil: output) == ["10.0.2.2", "9.9.9.9"])
}

@Test func aServerThatRefusesLeavesDigWithNothingToShow() {
    #expect(NetworkRepair.answers(fromDig: "104.20.23.154\n172.66.147.243\n"))
    #expect(!NetworkRepair.answers(fromDig: ""))
}

@Test func anEmulatorIsStartedWithTheServersThatAnswerWhenTheFirstOfTheMacRefuses() {
    // everything the Mac lists answers: the emulator finds them itself
    #expect(NetworkRepair.launchDNSServers(mac: ["192.168.1.254"], answering: ["192.168.1.254"]) == nil)
    #expect(NetworkRepair.launchDNSServers(mac: [], answering: []) == nil)
    // the first one refuses (Quad9 here), the second answers: it comes first, then the public ones
    #expect(NetworkRepair.launchDNSServers(mac: ["9.9.9.9", "1.1.1.1"], answering: ["1.1.1.1"]) == ["1.1.1.1", "8.8.8.8"])
    // none answers: the public ones are all that is left
    #expect(NetworkRepair.launchDNSServers(mac: ["9.9.9.9"], answering: []) == ["8.8.8.8", "1.1.1.1"])
}

@Test func startPassesTheDNSServersThatAnswerUnlessTheLaunchOptionsChoseSome() async throws {
    let runner = MockShellRunner()
    let service = EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", readFile: { _ in nil },
                                  launchDNS: { ["1.1.1.1", "8.8.8.8"] })
    try await service.start("Pixel_8")
    #expect(runner.commands == ["detached /sdk/emulator/emulator -avd Pixel_8 -dns-server 1.1.1.1,8.8.8.8"])

    let chosen = EmulatorService(runner: runner, sdk: AndroidSDK(root: "/sdk"),
                                 launchOptions: AndroidLaunchOptions(extraArguments: "-dns-server 9.9.9.9"), avdHome: "/avd",
                                 readFile: { _ in nil }, launchDNS: { ["1.1.1.1"] })
    try await chosen.start("Pixel_8")
    #expect(runner.commands.last == "detached /sdk/emulator/emulator -avd Pixel_8 -dns-server 9.9.9.9")
}

@Test func repairSwitchesPrivateDNSOffBeforeItRedirectsTheLookups() async throws {
    let runner = MockShellRunner()
    try await tools(runner).redirectDNS(pixel, to: "1.1.1.1")
    #expect(runner.commands.first == "\(adb) shell \(NetworkRepair.privateDNSOffScript)")
}

private let wifiProbeCommand = "\(adb) shell \(NetworkRepair.wifiProbe)"
private let joinCommand = "\(adb) shell cmd wifi connect-network AndroidWifi open"
private let notJoined = "Wifi is enabled\n==== Primary ClientModeManager instance ====\nWifi is not connected\n---\n16: wlan0: <NO-CARRIER> mtu 1500\n"
private let joinedWithAddress = "Wifi is enabled\nWifi is connected to \"AndroidWifi\"\n---\n16: wlan0: <UP>\n    inet 10.0.2.16/24 brd 10.0.2.255 scope global wlan0\n"
private let joinedWithout = "Wifi is enabled\nWifi is connected to \"AndroidWifi\"\n---\n16: wlan0: <UP,LOWER_UP> mtu 1500\n"

@Test func theWifiOfAnEmulatorIsToldFromWhatItSaysAndWhatItHas() {
    #expect(NetworkRepair.wifiHealth(fromProbe: notJoined) == .notJoined)
    #expect(NetworkRepair.wifiHealth(fromProbe: joinedWithAddress) == .joined)
    #expect(NetworkRepair.wifiHealth(fromProbe: joinedWithout) == .noAddress)
    // switched off on purpose, or not said at all: nothing to put right
    #expect(NetworkRepair.wifiHealth(fromProbe: "Wifi is disabled\n---\n") == .off)
    #expect(NetworkRepair.wifiHealth(fromProbe: "") == .joined)
    #expect(!EmulatorWifiHealth.off.isProblem)
    #expect(EmulatorWifiHealth.notJoined.isProblem && EmulatorWifiHealth.noAddress.isProblem)
}

@Test func theDHCPServerThatHandedOutTheDNSIsReadFromThePacket() {
    let packet = """
    op = BOOTREPLY
    server_identifier (ip): 192.168.1.254
    router (ip_mult): {192.168.1.254}
    domain_name_server (ip_mult): {9.9.9.9, 1.1.1.1}
    """
    let lease = NetworkRepair.dhcpDNS(fromPacket: packet)
    #expect(lease.server == "192.168.1.254")
    #expect(lease.dns == ["9.9.9.9", "1.1.1.1"])
    #expect(NetworkRepair.firstResolverInterface(fromScutil: "resolver #1\n  nameserver[0] : 9.9.9.9\n  if_index : 15 (en0)\n") == "en0")
    #expect(NetworkRepair.dhcpDNS(fromPacket: "").server == nil)
}

@Test func aFirstDNSServerThatRefusesIsWarnedAboutWithWhereItComesFrom() async {
    let scutilText = "resolver #1\n  nameserver[0] : 9.9.9.9\n  nameserver[1] : 1.1.1.1\n  if_index : 15 (en0)\n"
    let packet = "server_identifier (ip): 192.168.1.254\ndomain_name_server (ip_mult): {9.9.9.9, 1.1.1.1}\n"
    func dig(_ server: String) -> String { "/usr/bin/dig +time=2 +tries=1 +short @\(server) example.com" }
    let runner = ScriptedRunner([scutil: [.success(scutilText)], dig("9.9.9.9"): [.success("")], dig("1.1.1.1"): [.success("104.20.23.154\n")],
                                 "/usr/sbin/ipconfig getpacket en0": [.success(packet)]])
    let warning = await NetworkRepair.hostDNSWarning(runner: runner)
    #expect(warning == HostDNSWarning(server: "9.9.9.9", working: ["1.1.1.1", "8.8.8.8"], givenBy: "192.168.1.254"))
    #expect(warning?.summary.contains("192.168.1.254") == true)

    // a setting of the Mac's own (not in the lease) has no one to blame
    let manual = ScriptedRunner([scutil: [.success(scutilText)], dig("9.9.9.9"): [.success("")], dig("1.1.1.1"): [.success("104.20.23.154\n")],
                                 "/usr/sbin/ipconfig getpacket en0": [.success("domain_name_server (ip_mult): {8.8.4.4}\n")]])
    #expect(await NetworkRepair.hostDNSWarning(runner: manual)?.givenBy == nil)

    // everything answers, or nothing does (the Mac is offline): no warning
    let fine = ScriptedRunner([scutil: [.success(scutilText)], dig("9.9.9.9"): [.success("1.2.3.4\n")], dig("1.1.1.1"): [.success("1.2.3.4\n")]])
    #expect(await NetworkRepair.hostDNSWarning(runner: fine) == nil)
    let offline = ScriptedRunner([scutil: [.success(scutilText)]])
    #expect(await NetworkRepair.hostDNSWarning(runner: offline) == nil)
}

@MainActor
@Test func anEmulatorWithoutWifiWhoseLookupWorksIsOfferedTheWifi() async {
    let runner = ScriptedRunner([probe: [.success(answered)], wifiProbeCommand: [.success(notJoined)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    #expect(model.bannerIssue(for: pixel) == .wifi(.notJoined))
    // a broken lookup is the bigger problem
    let both = ScriptedRunner([probe: [.success(unknownHost)], wifiProbeCommand: [.success(notJoined)]])
    let other = makeModel(both)
    await other.checkEmulatorNetwork(pixel)
    #expect(other.bannerIssue(for: pixel) == .broken(.dnsDown))
}

@MainActor
@Test func joiningTheWifiClearsTheOfferWhenTheEmulatorGetsAnAddress() async {
    let runner = ScriptedRunner([probe: [.success(answered)], wifiProbeCommand: [.success(notJoined), .success(joinedWithAddress)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    #expect(await model.repairEmulatorWifi(pixel) == "The Wi-Fi of Pixel_8 is back.")
    #expect(runner.commands.contains(joinCommand))
    #expect(model.bannerIssue(for: pixel) == nil)
}

@MainActor
@Test func aWifiThatJoinsWithoutAnAddressBlamesTheSharedAccessPointAndKeepsSayingSo() async {
    let runner = ScriptedRunner([probe: [.success(answered)], wifiProbeCommand: [.success(notJoined), .success(joinedWithout)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    let report = await model.repairEmulatorWifi(pixel)
    #expect(report.contains("access point that the emulators share"))
    #expect(model.bannerIssue(for: pixel) == .wifiAccessPoint(report))
    // the next look does not take the offer back before the Wi-Fi works
    await model.checkEmulatorNetwork(pixel)
    #expect(model.bannerIssue(for: pixel) == .wifiAccessPoint(report))
}

@MainActor
@Test func aWifiThatNeverFindsItsNetworkIsPutRightByRestartingTheEmulatorAndKeepsSayingSo() async {
    // an emulator that started before the shared access point did (another emulator was started after it) never sees it
    let runner = ScriptedRunner([probe: [.success(answered)], wifiProbeCommand: [.success(notJoined)]])
    let model = makeModel(runner)
    await model.checkEmulatorNetwork(pixel)
    let report = await model.repairEmulatorWifi(pixel)
    #expect(report.contains("started before"))
    #expect(model.bannerIssue(for: pixel) == .wifiNeverJoins(report))
    // the next look does not take the offer back before the Wi-Fi works
    await model.checkEmulatorNetwork(pixel)
    #expect(model.bannerIssue(for: pixel) == .wifiNeverJoins(report))
}

@MainActor
@Test func aForcedRepairThatLeavesTheWifiUnjoinedOffersTheRestartAndSaysSo() async {
    let unjoined = "Wifi is enabled\n==== Primary ClientModeManager instance ====\nWifi is not connected\n"
    let runner = ScriptedRunner([probe: [.success(answered)], wifiStatusCommand: [.success(unjoined)]])
    let model = makeModel(runner)
    let report = await model.repairEmulatorNetwork(pixel, force: true)
    #expect(report.hasSuffix("Wifi is not connected. Restarting the emulator joins the Wi-Fi network again."))
    guard case .wifiNeverJoins = model.bannerIssue(for: pixel) else {
        Issue.record("no offer to restart: \(String(describing: model.bannerIssue(for: pixel)))")
        return
    }
}

@Test func theWifiAccessPointIsQuitByThePathOfTheSDKsOwn() async {
    let runner = MockShellRunner()
    await tools(runner).stopWifiDaemon()
    #expect(runner.commands == ["/usr/bin/pkill -f /sdk/emulator/netsimd"])
}
