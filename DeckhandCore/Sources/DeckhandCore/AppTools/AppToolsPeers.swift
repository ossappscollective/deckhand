import Foundation

/// Says which iOS simulator the app on the other end of a connection runs in, for an app that did not say (agent-bridge's own
/// React Native and Swift clients send no `udid`). An iOS simulator shares the Mac's network, so the app is a process of this Mac:
/// its socket tells the process, and the path of the process tells the simulator.
public protocol AppToolsPeerResolving: Sendable {
    /// `port` is the port the app connected from.
    func simulatorUDID(forRemotePort port: UInt16) async -> String?
}

public enum SimulatorProcessPaths {
    /// The UDID in the path of a process that runs inside a simulator: `…/CoreSimulator/Devices/<UDID>/data/…`.
    public static func udid(in path: String) -> String? {
        path.firstMatch(of: /\/CoreSimulator\/Devices\/([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\//)
            .map { String($0.1).uppercased() }
    }

    /// The process that holds the client end of a loopback connection from `port`, in the output of `lsof -nP -iTCP:<port> -F pn`.
    static func clientProcess(in output: String, port: UInt16) -> Int32? {
        var current: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p") {
                current = Int32(line.dropFirst())
            } else if line.hasPrefix("n"), let current {
                // the client says `127.0.0.1:<port>->127.0.0.1:8099`; the server, the other way round
                let name = line.dropFirst()
                if name.hasPrefix("127.0.0.1:\(port)->") || name.hasPrefix("[::1]:\(port)->") { return current }
            }
        }
        return nil
    }
}

/// Looks at the process table of this Mac with `lsof` and `ps`.
public struct ProcessTablePeerResolver: AppToolsPeerResolving {
    private let runner: any ShellRunner

    public init(runner: any ShellRunner = ProcessShellRunner()) {
        self.runner = runner
    }

    public func simulatorUDID(forRemotePort port: UInt16) async -> String? {
        guard let listing = try? await runner.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:ESTABLISHED", "-F", "pn"]),
              let pid = SimulatorProcessPaths.clientProcess(in: listing, port: port),
              let path = try? await runner.run("/bin/ps", ["-o", "comm=", "-p", String(pid)]) else { return nil }
        return SimulatorProcessPaths.udid(in: path.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
