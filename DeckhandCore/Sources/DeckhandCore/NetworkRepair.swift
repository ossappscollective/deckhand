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

    /// The IPv4 DNS servers `scutil --dns` lists, the ones that serve every name first. A server on the Mac's own loopback
    /// (a local resolver or a VPN's) is reached at the address the emulator gives the Mac.
    static func hostDNSServers(fromScutil output: String) -> [String] {
        var servers: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /nameserver\[\d+\]\s*:\s*(\d{1,3}(?:\.\d{1,3}){3})\s*$/) else { continue }
            var address = String(match.1)
            if address.hasPrefix("127.") { address = hostAlias }
            if !servers.contains(address) { servers.append(address) }
        }
        return servers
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
