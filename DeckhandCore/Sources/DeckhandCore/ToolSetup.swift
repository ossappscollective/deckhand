import Foundation

/// Where an `OptionalTool` stands on this Mac: not there, there, or too old to do what Deckhand asks of it.
public struct ToolStatus: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case missing
        case ready
        /// Older than `OptionalTool.minimumVersion`: something Deckhand uses is not there.
        case tooOld(minimum: String)
    }

    public let tool: OptionalTool
    public let path: String?
    public let version: String?

    public var id: String { tool.id }

    public init(tool: OptionalTool, path: String?, version: String?) {
        self.tool = tool
        self.path = path
        self.version = version
    }

    public var state: State {
        guard path != nil else { return .missing }
        if let minimum = tool.minimumVersion, let version, ToolVersion.isOlder(version, than: minimum) { return .tooOld(minimum: minimum) }
        return .ready
    }

    /// What to run to get the tool, or to get it up to date.
    public var command: String? {
        switch state {
        case .missing: tool.installCommand
        case .tooOld: tool.upgradeCommand
        case .ready: nil
        }
    }

    public var summary: String {
        switch state {
        case .missing: "Not installed"
        case .ready: version.map { "Version \($0)" } ?? "Installed"
        case .tooOld(let minimum): "Version \(version ?? "?"): \(tool.displayName) \(minimum) or later is needed"
        }
    }
}

/// Versions as the programs print them (`0.6.0`, `3.1`, `7.1.1`), by their numbers.
public enum ToolVersion {
    /// The first dotted number in the first line of what a program says when asked for its version.
    public static func parse(_ output: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).first,
              let range = line.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return nil }
        return String(line[range])
    }

    public static func isOlder(_ version: String, than other: String) -> Bool {
        version.compare(other, options: .numeric) == .orderedAscending
    }
}

/// Finds each `OptionalTool` and asks it for its version. It asks nothing of the network, nor of Homebrew.
public struct ToolInspector: Sendable {
    private let runner: any ShellRunner
    private let locate: @Sendable (OptionalTool) -> String?
    private let locateBrew: @Sendable () -> String?

    public static let brewPaths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    public init(runner: any ShellRunner = ProcessShellRunner(),
                locate: @escaping @Sendable (OptionalTool) -> String? = { $0.locate() },
                locateBrew: @escaping @Sendable () -> String? = { brewPaths.first { FileManager.default.isExecutableFile(atPath: $0) } }) {
        self.runner = runner
        self.locate = locate
        self.locateBrew = locateBrew
    }

    public var hasHomebrew: Bool { locateBrew() != nil }

    public var brewPath: String? { locateBrew() }

    /// What is installed.
    public func installed() async -> [ToolStatus] {
        await withTaskGroup(of: (Int, ToolStatus).self) { group in
            for (index, tool) in OptionalTool.allCases.enumerated() {
                group.addTask { (index, await status(of: tool)) }
            }
            var found: [(Int, ToolStatus)] = []
            for await item in group { found.append(item) }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    public func status(of tool: OptionalTool) async -> ToolStatus {
        guard let path = locate(tool) else { return ToolStatus(tool: tool, path: nil, version: nil) }
        // a program that cannot say its version (bundletool without Java) is still installed
        let output = try? await runner.run(path, tool.versionArguments)
        return ToolStatus(tool: tool, path: path, version: output.flatMap(ToolVersion.parse))
    }
}

/// What the tools page of Settings shows.
@MainActor @Observable
public final class ToolSetupModel {
    public private(set) var statuses: [ToolStatus] = []
    public private(set) var isChecking = false
    public private(set) var hasHomebrew = true

    /// Why the last thing asked of Homebrew was not done.
    public private(set) var failure: String?

    private let inspector: ToolInspector
    private let runner: any ShellRunner
    private let scriptDirectory: String

    public init(inspector: ToolInspector = ToolInspector(), runner: any ShellRunner = ProcessShellRunner(),
                scriptDirectory: String = NSTemporaryDirectory()) {
        self.inspector = inspector
        self.runner = runner
        self.scriptDirectory = scriptDirectory
        hasHomebrew = inspector.hasHomebrew
    }

    /// Runs the install or the upgrade of a tool in a window of `terminal`: it asks for nothing, and Homebrew shows what it does.
    /// A terminal's shell may not have Homebrew on its path, so the command names it in full.
    public func runInTerminal(_ status: ToolStatus, in terminal: TerminalApp) async {
        failure = nil
        guard let command = status.command, let brew = inspector.brewPath else {
            failure = "Homebrew is not installed: see brew.sh, or run the command yourself."
            return
        }
        let commandLine = command.replacingOccurrences(of: "brew ", with: "\(TerminalLauncher.quote(brew)) ", options: .anchored)
        do {
            try await TerminalLauncher.open(commandLine, in: terminal, runner: runner, directory: scriptDirectory)
        } catch {
            failure = ErrorMessage.friendly(error)
        }
    }

    public func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        hasHomebrew = inspector.hasHomebrew
        statuses = await inspector.installed()
    }

    public func status(of tool: OptionalTool) -> ToolStatus? { statuses.first { $0.tool == tool } }
}
