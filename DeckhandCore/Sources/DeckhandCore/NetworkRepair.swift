import Foundation

/// What is wrong with an emulator's network, told apart by what a lookup says.
public enum EmulatorNetworkHealth: Equatable, Sendable {
    case healthy
    /// Names do not resolve although addresses answer: the emulator's own DNS forwarder (10.0.2.3) is stuck. The
    /// emulator finds the DNS servers of the Mac once, when it starts, and a Mac that slept or changed network
    /// leaves it asking a server that no longer answers.
    case dnsDown
    /// Nothing gets out.
    case unreachable
}

/// What an emulator's Wi-Fi is doing, which a lookup cannot tell: mobile data answers it all while the Wi-Fi never joined.
public enum EmulatorWifiHealth: Equatable, Sendable {
    /// Joined, with an address.
    case joined
    /// Switched on, and not joined to any network. Android pauses a network after one failed DHCP and then finds "No candidates".
    case notJoined
    /// Joined, and `wlan0` has no address: nothing answered its DHCP.
    case noAddress
    /// Switched off (or the guest has no Wi-Fi to ask): the person's choice.
    case off

    public var isProblem: Bool { self == .notJoined || self == .noAddress }
}

/// A DNS server of the Mac that refuses what the Mac itself gets answered by the next server. The emulator takes the first server of the
/// Mac only, so that one decides what an emulator can resolve.
public struct HostDNSWarning: Equatable, Sendable {
    /// The first server of the Mac, which does not answer.
    public let server: String
    /// The servers of the Mac that do answer, if any, and the ones Deckhand uses for an emulator it starts.
    public let working: [String]
    /// The DHCP server of the network that hands `server` out, or nil when the setting is the Mac's own (a manual setting, a VPN).
    public let givenBy: String?

    public init(server: String, working: [String], givenBy: String?) {
        self.server = server
        self.working = working
        self.givenBy = givenBy
    }

    public var summary: String {
        let origin = givenBy.map { "The network gives it out (its DHCP server, \($0))" } ?? "It is set on this Mac"
        return "The first DNS server of your Mac, \(server), refuses to answer. \(origin); the Mac falls back to the next one without telling, "
            + "but an emulator takes the first only. Emulators that Deckhand starts use \(working.joined(separator: ", ")) instead."
    }
}

/// Why an emulator's DNS could not be put right while it runs.
public enum NetworkRepairError: Error, Equatable, Sendable, LocalizedError {
    /// The system image has no `su`: Play Store images are built without it.
    case needsRoot

    public var errorDescription: String? {
        switch self {
        case .needsRoot:
            "This emulator's system image does not allow changing its DNS (images with the Play Store do not). Restarting it makes it find the DNS of your Mac again."
        }
    }
}

enum NetworkRepair {
    /// Where the emulator's own DNS forwarder is, as every guest sees it.
    static let emulatorDNS = "10.0.2.3"
    /// The Mac's own loopback, as the guest reaches it.
    static let hostAlias = "10.0.2.2"
    static let fallbackDNS = "8.8.8.8"
    /// Public servers to try after the Mac's own: the Mac may not have told its network yet, or may have no resolver the
    /// emulator can reach.
    static let publicDNS = ["8.8.8.8", "1.1.1.1"]

    /// One lookup: `unknown host` when the resolver gets no answer, which a lookup that resolves but whose packets are lost
    /// (a network that drops ping) does not say. A resolver that never answers takes about ten seconds to give up. `adb shell`
    /// passes ping's exit status on, and a lookup that fails is the answer here, so the command always ends well.
    static let probe = "ping -c 1 -W 3 example.com 2>&1 || true"

    static func health(fromProbe output: String) -> EmulatorNetworkHealth {
        let text = output.lowercased()
        if text.contains("unknown host") || text.contains("name or service not known") || text.contains("bad address") {
            return .dnsDown
        }
        if text.contains("network is unreachable") || text.contains("no route to host") { return .unreachable }
        return .healthy
    }

    /// The IPv4 DNS servers `scutil --dns` lists, the ones that serve every name first, as the Mac itself reaches them.
    static func macDNSServers(fromScutil output: String) -> [String] {
        var servers: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /nameserver\[\d+\]\s*:\s*(\d{1,3}(?:\.\d{1,3}){3})\s*$/) else { continue }
            let address = String(match.1)
            if !servers.contains(address) { servers.append(address) }
        }
        return servers
    }

    /// The same servers as a guest reaches them: one on the Mac's own loopback (a local resolver or a VPN's) is at the address
    /// the emulator gives the Mac.
    static func hostDNSServers(fromScutil output: String) -> [String] {
        var servers: [String] = []
        for address in macDNSServers(fromScutil: output) {
            let reached = address.hasPrefix("127.") ? hostAlias : address
            if !servers.contains(reached) { servers.append(reached) }
        }
        return servers
    }

    /// Whether `dig +short` got an address back: a server that refuses, or says nothing, leaves it empty.
    static func answers(fromDig output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { isIPv4($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// What to hand `emulator -dns-server`, or nil to leave the emulator to find the Mac's servers itself. The emulator asks the
    /// first server of the Mac only, and a Mac whose first server refuses what the Mac itself gets answered by the next one
    /// (a resolver that blocks by law, a VPN that left its server behind) leaves every name unresolved in the guest, restart or not.
    static func launchDNSServers(mac: [String], answering: Set<String>) -> [String]? {
        guard !mac.isEmpty, !mac.allSatisfy(answering.contains) else { return nil }
        var servers = mac.filter(answering.contains)
        for server in publicDNS where !servers.contains(server) { servers.append(server) }
        return Array(servers.prefix(4))
    }

    /// Which of `servers` answer a lookup from this Mac.
    static func answeringServers(_ servers: [String], runner: any ShellRunner) async -> Set<String> {
        var answering = Set<String>()
        await withTaskGroup(of: String?.self) { group in
            for server in servers {
                group.addTask {
                    let output = try? await runner.run("/usr/bin/dig", ["+time=2", "+tries=1", "+short", "@" + server, "example.com"])
                    return output.map(answers(fromDig:)) == true ? server : nil
                }
            }
            for await server in group { if let server { answering.insert(server) } }
        }
        return answering
    }

    /// The DNS servers an emulator should be started with, when the Mac's own cannot be trusted to answer it (see `launchDNSServers`).
    static func launchDNSServers(runner: any ShellRunner) async -> [String]? {
        let mac = macDNSServers(fromScutil: (try? await runner.run("/usr/sbin/scutil", ["--dns"])) ?? "")
        guard !mac.isEmpty else { return nil }
        return launchDNSServers(mac: mac, answering: await answeringServers(mac, runner: runner))
    }

    /// Whether the first DNS server of the Mac refuses while another answers, and where the setting comes from.
    static func hostDNSWarning(runner: any ShellRunner) async -> HostDNSWarning? {
        let scutil = (try? await runner.run("/usr/sbin/scutil", ["--dns"])) ?? ""
        let mac = macDNSServers(fromScutil: scutil)
        guard let first = mac.first else { return nil }
        let answering = await answeringServers(mac, runner: runner)
        guard !answering.isEmpty, !answering.contains(first),
              let used = launchDNSServers(mac: mac, answering: answering) else { return nil }
        var givenBy: String?
        if let interface = firstResolverInterface(fromScutil: scutil),
           let packet = try? await runner.run("/usr/sbin/ipconfig", ["getpacket", interface]) {
            let lease = dhcpDNS(fromPacket: packet)
            if lease.dns.contains(first) { givenBy = lease.server }
        }
        return HostDNSWarning(server: first, working: used, givenBy: givenBy)
    }

    /// Android asks the emulator's forwarder over TLS (port 853) first and goes on doing so while that connects, which a redirect of
    /// port 53 never sees. Switches that off unless the person chose a provider of their own.
    static let privateDNSOffScript = #"case "$(settings get global private_dns_mode)" in null|""|opportunistic) settings put global private_dns_mode off;; esac"#

    /// What the guest says of its Wi-Fi, and then what `wlan0` has, in one go.
    static let wifiProbe = "cmd wifi status 2>&1; echo ---; ip -4 addr show wlan0 2>&1"

    static func wifiHealth(fromProbe output: String) -> EmulatorWifiHealth {
        let parts = output.components(separatedBy: "\n---")
        let status = parts[0]
        if status.contains("Wifi is not connected") { return .notJoined }
        if status.contains("Wifi is connected") {
            return parts.count > 1 && parts[1].contains("inet ") ? .joined : .noAddress
        }
        // disabled, or the guest does not say: nothing to put right
        return status.contains("Wifi is disabled") ? .off : .joined
    }

    /// The interface the Mac's first resolver uses, as `scutil --dns` says it (`if_index : 15 (en0)`).
    static func firstResolverInterface(fromScutil output: String) -> String? {
        output.firstMatch(of: /if_index\s*:\s*\d+\s*\((\w+)\)/).map { String($0.1) }
    }

    /// The DHCP server and the DNS servers it handed out, from `ipconfig getpacket`.
    static func dhcpDNS(fromPacket output: String) -> (server: String?, dns: [String]) {
        var server: String?
        var dns: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            if let match = line.firstMatch(of: /server_identifier \(ip\):\s*(\S+)/) { server = String(match.1) }
            if let match = line.firstMatch(of: /domain_name_server \(ip_mult\):\s*\{([^}]*)\}/) {
                dns = match.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
        }
        return (server, dns)
    }

    /// The line of `cmd wifi status` that says whether the guest has joined a network.
    static func wifiLine(fromStatus output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.first { $0.hasPrefix("Wifi is connected") || $0.hasPrefix("Wifi is not connected") }
            ?? lines.first { $0.hasPrefix("Wifi is disabled") }
    }

    static func isIPv4(_ value: String) -> Bool {
        value.wholeMatch(of: /\d{1,3}(?:\.\d{1,3}){3}/) != nil
    }

    /// Sends every lookup the guest makes to the emulator's forwarder to `server` instead, from a chain of its own so that
    /// running it again only changes the server. Needs root: it runs under `su`. Making the chain fails when it exists
    /// already, which is no reason to stop, so that step is followed by `;` where the others need the one before them.
    static func redirectDNSScript(to server: String) -> String {
        let target = isIPv4(server) ? server : fallbackDNS
        let jumps = "for p in udp tcp; do "
            + "while iptables -t nat -D OUTPUT -d \(emulatorDNS) -p $p --dport 53 -j DECKHAND_DNS 2>/dev/null; do :; done; "
            + "iptables -t nat -I OUTPUT -d \(emulatorDNS) -p $p --dport 53 -j DECKHAND_DNS || exit 1; done"
        return "iptables -t nat -N DECKHAND_DNS 2>/dev/null; " + [
            "iptables -t nat -F DECKHAND_DNS",
            "iptables -t nat -A DECKHAND_DNS -p udp -j DNAT --to-destination \(target):53",
            "iptables -t nat -A DECKHAND_DNS -p tcp -j DNAT --to-destination \(target):53",
            jumps,
        ].joined(separator: " && ")
    }
}
