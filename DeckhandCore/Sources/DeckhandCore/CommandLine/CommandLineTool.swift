import Foundation

/// The shells whose startup files Deckhand may put its directory in.
public enum ShellKind: String, CaseIterable, Sendable {
    case zsh, bash, fish
    /// sh, dash, ksh and what is not known: they read `~/.profile`.
    case posix

    public init(shellPath: String?) {
        switch ((shellPath ?? "") as NSString).lastPathComponent {
        case "zsh": self = .zsh
        case "bash": self = .bash
        case "fish": self = .fish
        default: self = .posix
        }
    }
}

/// The program that is put on the PATH of the user (`deckhand`, the command line of Deckhand), and the version it carries.
public enum CommandLineScript {
    /// The line that says a file is Deckhand's, and which version of it.
    public static let marker = "# deckhand-command-line-tool version "

    /// The version a script says it is, nil for a file that is not ours.
    public static func version(of script: String) -> Int? {
        for line in script.split(separator: "\n", maxSplits: 12, omittingEmptySubsequences: false).prefix(12) where line.hasPrefix(marker) {
            return Int(line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}

/// The lines Deckhand writes into the startup files of a shell, between two markers, so they can be found, replaced and removed.
public enum StartupBlock {
    public static let begin = "# >>> deckhand >>>"
    public static let end = "# <<< deckhand <<<"

    /// The block that puts `directory` on the PATH of `shell`. A directory under the home is written with `$HOME`, so the file can
    /// be copied to another Mac.
    public static func text(for shell: ShellKind, directory: String, home: String) -> String {
        let shown = directory == home ? "$HOME" : directory.hasPrefix(home + "/") ? "$HOME" + directory.dropFirst(home.count) : directory
        switch shell {
        case .fish:
            return """
                \(begin)
                # Put by Deckhand (Settings › Command line tool). Remove this block, or uninstall there, to take it away.
                if functions -q fish_add_path
                    fish_add_path --global --append "\(shown)"
                else if not contains -- "\(shown)" $PATH
                    set -gx PATH $PATH "\(shown)"
                end
                \(end)
                """
        case .zsh:
            return """
                \(begin)
                # Put by Deckhand (Settings › Command line tool): ~/.zshenv is read by every zsh, interactive or not, login or not.
                # Remove this block, or uninstall in Deckhand, to take it away.
                case ":$PATH:" in *":\(shown):"*) ;; *) export PATH="$PATH:\(shown)" ;; esac
                \(end)
                """
        case .bash, .posix:
            return """
                \(begin)
                # Put by Deckhand (Settings › Command line tool). Remove this block, or uninstall in Deckhand, to take it away.
                case ":$PATH:" in *":\(shown):"*) ;; *) PATH="$PATH:\(shown)"; export PATH ;; esac
                \(end)
                """
        }
    }

    public static func contains(_ text: String) -> Bool { text.contains(begin) && text.contains(end) }

    /// `text` with the block in it: the block already there is replaced where it is, and a new one goes at the end, after a blank
    /// line. Whatever else the file holds is untouched.
    public static func insert(_ block: String, into text: String) -> String {
        if let range = blockRange(in: text) {
            var result = text
            result.replaceSubrange(range, with: block)
            return result
        }
        if text.isEmpty { return block + "\n" }
        return text + (text.hasSuffix("\n") ? "" : "\n") + "\n" + block + "\n"
    }

    /// `text` without the block, and without the blank line that was put before it.
    public static func remove(from text: String) -> String {
        guard let range = blockRange(in: text) else { return text }
        var result = text
        var upper = range.upperBound
        if upper < result.endIndex, result[upper] == "\n" { upper = result.index(after: upper) }
        var lower = range.lowerBound
        // the blank line that went before the block
        if lower > result.startIndex, result[result.index(before: lower)] == "\n" {
            let before = result.index(before: lower)
            if before > result.startIndex, result[result.index(before: before)] == "\n" { lower = before }
        }
        result.removeSubrange(lower..<upper)
        return result
    }

    private static func blockRange(in text: String) -> Range<String.Index>? {
        guard let start = text.range(of: begin), let finish = text.range(of: end, range: start.upperBound..<text.endIndex) else { return nil }
        return start.lowerBound..<finish.upperBound
    }
}

/// A startup file that may get the block.
public struct StartupTarget: Equatable, Sendable {
    public var shell: ShellKind
    public var path: String
    /// The file is Deckhand's alone (fish's `conf.d/deckhand.fish`): uninstalling deletes it.
    public var ownedByDeckhand: Bool
}

public enum StartupPlan {
    /// The files that get the block for the shells of this user: the login shell, and each other shell that has startup files.
    /// zsh reads `~/.zshenv` always; bash on macOS reads the first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists
    /// (and `~/.bashrc` when it is there); fish reads its `conf.d`; sh, dash and ksh read `~/.profile`.
    public static func targets(home: String, loginShell: String?, exists: (String) -> Bool) -> [StartupTarget] {
        let login = ShellKind(shellPath: loginShell)
        func file(_ name: String) -> String { home + "/" + name }
        var shells: [ShellKind] = [login]
        if login != .zsh { shells.append(.zsh) }
        if login != .bash, exists(file(".bash_profile")) || exists(file(".bash_login")) || exists(file(".bashrc")) { shells.append(.bash) }
        if login != .fish, exists(home + "/.config/fish") { shells.append(.fish) }
        if login != .posix, exists(file(".profile")) { shells.append(.posix) }
        var targets: [StartupTarget] = []
        for shell in shells {
            switch shell {
            case .zsh:
                targets.append(StartupTarget(shell: .zsh, path: file(".zshenv"), ownedByDeckhand: false))
            case .bash:
                let loginFile = [".bash_profile", ".bash_login", ".profile"].first { exists(file($0)) } ?? ".bash_profile"
                targets.append(StartupTarget(shell: .bash, path: file(loginFile), ownedByDeckhand: false))
                if exists(file(".bashrc")) { targets.append(StartupTarget(shell: .bash, path: file(".bashrc"), ownedByDeckhand: false)) }
            case .fish:
                targets.append(StartupTarget(shell: .fish, path: home + "/.config/fish/conf.d/deckhand.fish", ownedByDeckhand: true))
            case .posix:
                targets.append(StartupTarget(shell: .posix, path: file(".profile"), ownedByDeckhand: false))
            }
        }
        // a file that two shells share (bash and sh both read ~/.profile) gets one block
        var seen: Set<String> = []
        return targets.filter { seen.insert($0.path).inserted }
    }

    /// Every file that may hold a block, for the uninstall.
    public static func candidates(home: String) -> [StartupTarget] {
        [StartupTarget(shell: .zsh, path: home + "/.zshenv", ownedByDeckhand: false),
         StartupTarget(shell: .bash, path: home + "/.bash_profile", ownedByDeckhand: false),
         StartupTarget(shell: .bash, path: home + "/.bash_login", ownedByDeckhand: false),
         StartupTarget(shell: .bash, path: home + "/.bashrc", ownedByDeckhand: false),
         StartupTarget(shell: .posix, path: home + "/.profile", ownedByDeckhand: false),
         StartupTarget(shell: .fish, path: home + "/.config/fish/conf.d/deckhand.fish", ownedByDeckhand: true)]
    }
}

public enum PathCheck {
    /// Whether `directory` is one of the entries of a PATH (a trailing slash, `~` and `$HOME` mean the same place).
    public static func contains(_ directory: String, in path: String, home: String) -> Bool {
        func normal(_ entry: String) -> String {
            var text = entry
            if text.hasPrefix("~") { text = home + text.dropFirst() }
            text = text.replacingOccurrences(of: "$HOME", with: home)
            while text.count > 1, text.hasSuffix("/") { text.removeLast() }
            return text
        }
        let wanted = normal(directory)
        return path.split(separator: ":").contains { normal(String($0)) == wanted }
    }

    /// The first `deckhand` file on a PATH that is not `ours`, when it comes before it (or ours is not on the PATH at all).
    public static func shadowing(_ ours: String, in path: String, home: String, exists: (String) -> Bool) -> String? {
        for entry in path.split(separator: ":") {
            let candidate = (String(entry).hasSuffix("/") ? String(entry) : String(entry) + "/") + "deckhand"
            guard exists(candidate) else { continue }
            return candidate == ours ? nil : candidate
        }
        return nil
    }
}

public enum CommandLineInstallState: Equatable, Sendable {
    case notInstalled
    case installed(version: Int)
    /// The copy is of an older version than the one in this Deckhand.
    case outdated(installed: Int, bundled: Int)
    /// A file called deckhand is there that is not ours: it is not touched.
    case foreign
}

public struct CommandLineStatus: Equatable, Sendable {
    public var state: CommandLineInstallState
    public var directory: String
    /// Whether the directory is on the PATH of the login shell, nil when that is not known yet.
    public var onPath: Bool?
    /// Another `deckhand` that comes first on the PATH of the login shell.
    public var shadowedBy: String?
}

public struct StartupWrite: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case written
        case unchanged
        /// The file is a symlink to somewhere outside the home: left alone.
        case skippedSymlink(to: String)
        case failed(String)
    }

    public var path: String
    public var outcome: Outcome
}

public struct CommandLineError: Error, LocalizedError, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Installs and removes the command line of Deckhand under a home directory (a parameter, so tests never touch the real one).
public struct CommandLineInstaller: Sendable {
    public let home: String
    public let bundledScript: URL?

    public init(home: String = NSHomeDirectory(), bundledScript: URL?) {
        self.home = home
        self.bundledScript = bundledScript
    }

    public var defaultDirectory: String { home + "/.local/bin" }

    public func bundledVersion() -> Int? {
        bundledScript.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap(CommandLineScript.version(of:))
    }

    /// Where the copy is, what it is, and (when `loginPath` is known) whether the shell finds it.
    public func status(directory: String? = nil, loginPath: String? = nil) -> CommandLineStatus {
        let directory = directory ?? defaultDirectory
        let file = directory + "/deckhand"
        var state = CommandLineInstallState.notInstalled
        if FileManager.default.fileExists(atPath: file) {
            if let text = try? String(contentsOfFile: file, encoding: .utf8), let version = CommandLineScript.version(of: text) {
                if let bundled = bundledVersion(), version < bundled {
                    state = .outdated(installed: version, bundled: bundled)
                } else {
                    state = .installed(version: version)
                }
            } else {
                state = .foreign
            }
        }
        var onPath: Bool?
        var shadowedBy: String?
        if let loginPath {
            onPath = PathCheck.contains(directory, in: loginPath, home: home)
            shadowedBy = PathCheck.shadowing(file, in: loginPath, home: home) { FileManager.default.isExecutableFile(atPath: $0) }
        }
        return CommandLineStatus(state: state, directory: directory, onPath: onPath, shadowedBy: shadowedBy)
    }

    /// Copies the script into `directory` (a copy, not a link: it survives Deckhand being moved or updated). Refuses to replace a file
    /// that is not ours.
    public func install(directory: String? = nil) throws {
        guard let bundledScript else { throw CommandLineError("This build of Deckhand has no command line tool inside it.") }
        let directory = directory ?? defaultDirectory
        let file = directory + "/deckhand"
        if FileManager.default.fileExists(atPath: file), status(directory: directory).state == .foreign {
            throw CommandLineError("\(file) exists and is not Deckhand's: it is left alone.")
        }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let temporary = directory + "/.deckhand.\(UUID().uuidString)"
        try FileManager.default.copyItem(atPath: bundledScript.path, toPath: temporary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: temporary)
        if FileManager.default.fileExists(atPath: file) { try FileManager.default.removeItem(atPath: file) }
        try FileManager.default.moveItem(atPath: temporary, toPath: file)
    }

    /// Refreshes the copy of a user who installed it, when it is ours and older than the one in this Deckhand. Says whether it did.
    @discardableResult
    public func refreshIfInstalled(directory: String? = nil) -> Bool {
        let directory = directory ?? defaultDirectory
        guard case .outdated = status(directory: directory).state else { return false }
        return (try? install(directory: directory)) != nil
    }

    /// The command that copies the script to a directory that needs the administrator (`/usr/local/bin`), for `osascript`.
    public func administratorScript(directory: String) -> String? {
        guard let bundledScript else { return nil }
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = "mkdir -p \(quoted(directory)) && cp \(quoted(bundledScript.path)) \(quoted(directory + "/deckhand")) && chmod 755 \(quoted(directory + "/deckhand"))"
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }

    // MARK: Startup files

    /// What `writeStartupBlocks` would write: each file, and the block that goes in it.
    public func startupPreview(directory: String? = nil, loginShell: String?) -> [(target: StartupTarget, block: String)] {
        let directory = directory ?? defaultDirectory
        return StartupPlan.targets(home: home, loginShell: loginShell) { FileManager.default.fileExists(atPath: $0) }
            .map { ($0, StartupBlock.text(for: $0.shell, directory: directory, home: home)) }
    }

    /// Puts the block in the startup files of the user's shells, each one once, and keeps `<file>.deckhand-backup` of a file the first
    /// time it is changed. A file that is a symlink to somewhere outside the home is not written.
    public func writeStartupBlocks(directory: String? = nil, loginShell: String?) -> [StartupWrite] {
        startupPreview(directory: directory, loginShell: loginShell).map { target, block in
            StartupWrite(path: target.path, outcome: write(block, to: target))
        }
    }

    private func write(_ block: String, to target: StartupTarget) -> StartupWrite.Outcome {
        let manager = FileManager.default
        var path = target.path
        if let destination = try? manager.destinationOfSymbolicLink(atPath: path) {
            let resolved = destination.hasPrefix("/") ? destination : ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(destination)
            let standard = (resolved as NSString).standardizingPath
            guard standard.hasPrefix(home + "/") else { return .skippedSymlink(to: standard) }
            path = standard
        }
        do {
            let existing = manager.fileExists(atPath: path) ? try String(contentsOfFile: path, encoding: .utf8) : nil
            let updated = StartupBlock.insert(block, into: existing ?? "")
            if updated == existing { return .unchanged }
            if existing != nil, !manager.fileExists(atPath: path + ".deckhand-backup") {
                try manager.copyItem(atPath: path, toPath: path + ".deckhand-backup")
            }
            try manager.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try updated.write(toFile: path, atomically: true, encoding: .utf8)
            return .written
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Takes the block out of every startup file that has it, and deletes the file that is Deckhand's alone. Nothing else is restored.
    @discardableResult
    public func removeStartupBlocks() -> [StartupWrite] {
        let manager = FileManager.default
        var results: [StartupWrite] = []
        for target in StartupPlan.candidates(home: home) {
            var path = target.path
            if let destination = try? manager.destinationOfSymbolicLink(atPath: path) {
                let resolved = destination.hasPrefix("/") ? destination : ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(destination)
                let standard = (resolved as NSString).standardizingPath
                guard standard.hasPrefix(home + "/") else { continue }
                path = standard
            }
            guard let text = try? String(contentsOfFile: path, encoding: .utf8), StartupBlock.contains(text) else { continue }
            do {
                let cleaned = StartupBlock.remove(from: text)
                if target.ownedByDeckhand, cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try manager.removeItem(atPath: path)
                } else {
                    try cleaned.write(toFile: path, atomically: true, encoding: .utf8)
                }
                results.append(StartupWrite(path: target.path, outcome: .written))
            } catch {
                results.append(StartupWrite(path: target.path, outcome: .failed(error.localizedDescription)))
            }
        }
        return results
    }

    /// Removes the copy (when it is ours) and the blocks.
    public func uninstall(directory: String? = nil) throws {
        let directory = directory ?? defaultDirectory
        let file = directory + "/deckhand"
        if FileManager.default.fileExists(atPath: file) {
            guard status(directory: directory).state != .foreign else { throw CommandLineError("\(file) is not Deckhand's: it is left alone.") }
            try FileManager.default.removeItem(atPath: file)
        }
        removeStartupBlocks()
    }
}

/// Asks the login shell of the user for its PATH, which is not the PATH of a program started from the Finder.
public enum LoginShellPath {
    public static func arguments(for shell: ShellKind) -> [String] {
        shell == .fish ? ["-c", "string join : $PATH"] : ["-ilc", "printf %s \"$PATH\""]
    }

    /// The PATH the shell at `shellPath` ends up with, or nil when it does not answer within `timeout` seconds. Blocks: call it off
    /// the main thread.
    ///
    /// The shell gets a session of its own: an interactive shell that finds a terminal it does not own (Deckhand or its tests started
    /// from a terminal, or a CI runner) is stopped by SIGTTOU when it tries to take the terminal, and would never answer.
    public static func read(shellPath: String, environment: [String: String]? = nil, timeout: TimeInterval = 5) -> String? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        defer { close(readEnd) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&actions, readEnd)
        posix_spawn_file_actions_addclose(&actions, writeEnd)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let arguments = [shellPath] + arguments(for: ShellKind(shellPath: shellPath))
        let variables = (environment ?? ProcessInfo.processInfo.environment).map { "\($0.key)=\($0.value)" }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, shellPath, &actions, &attributes, argv, envp)
        close(writeEnd)
        guard spawned == 0 else { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            guard Date() < deadline else {
                kill(-pid, SIGKILL)   // the shell leads its session
                waitpid(pid, &status, 0)
                return nil
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(readEnd, &buffer, buffer.count)
            if count <= 0 { break }
            output.append(contentsOf: buffer[0..<count])
        }
        // an interactive shell may print a banner: the PATH is the last line
        let line = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let exited = (status & 0x7f) == 0 && ((status >> 8) & 0xff) == 0
        return exited && !line.isEmpty ? line : nil
    }
}
