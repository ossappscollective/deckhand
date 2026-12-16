import Foundation

/// The one input process Baguette runs for a real iPhone, whoever touches it: the mirror, the tools of an assistant, the keyboard typer.
/// A phone takes its touches from one connection at a time, and a second `baguette input` for it leaves the first, or itself, without
/// touches. (A simulator takes several.)
public actor InputSessionPool {
    public static let shared = InputSessionPool()

    private var sessions: [String: SimulatorInputSession] = [:]

    public func session(for udid: String, executable: String, runner: any ShellRunner = ProcessShellRunner()) async throws -> SimulatorInputSession {
        if let session = sessions[udid], session.isAlive { return session }
        let session = SimulatorInputSession(executable: executable, udid: udid, runner: runner)
        try await session.start()
        sessions[udid] = session
        return session
    }

    public func end(_ udid: String) {
        sessions.removeValue(forKey: udid)?.stop()
    }
}
