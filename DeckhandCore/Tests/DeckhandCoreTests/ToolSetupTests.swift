import Foundation
import Testing
@testable import DeckhandCore

@Suite struct ToolSetupTests {
    private func inspector(_ runner: MockShellRunner, installed: [OptionalTool: String], homebrew: Bool = true) -> ToolInspector {
        ToolInspector(runner: runner, locate: { installed[$0] }, locateBrew: { homebrew ? "/opt/homebrew/bin/brew" : nil })
    }

    @Test func `a version is the first dotted number of the first line`() {
        #expect(ToolVersion.parse("0.6.0\n") == "0.6.0")
        #expect(ToolVersion.parse("scrcpy 3.1 <https://github.com/Genymobile/scrcpy>\n\n dependencies: 9.9") == "3.1")
        #expect(ToolVersion.parse("ffmpeg version 7.1.1 Copyright (c) 2000-2025") == "7.1.1")
        #expect(ToolVersion.parse("1.18.1") == "1.18.1")
        #expect(ToolVersion.parse("usage: baguette") == nil)
    }

    @Test func `versions compare by their numbers and not their letters`() {
        #expect(ToolVersion.isOlder("0.6.0", than: "0.10.0"))
        #expect(ToolVersion.isOlder("3.1", than: "3.1.1"))
        #expect(!ToolVersion.isOlder("0.6.0", than: "0.6.0"))
        #expect(!ToolVersion.isOlder("7.1.1", than: "7.1"))
    }

    @Test func `a tool that is not found is missing and offers its install command`() async {
        let status = await inspector(MockShellRunner(), installed: [:]).status(of: .scrcpy)
        #expect(status.state == .missing)
        #expect(status.command == "brew install scrcpy")
    }

    @Test func `an installed tool says its version, asked the way it wants`() async {
        let runner = MockShellRunner()
        runner.responses["/opt/homebrew/bin/baguette --version"] = .success("0.6.0\n")
        runner.responses["/opt/homebrew/bin/bundletool version"] = .success("1.18.1\n")
        runner.responses["/opt/homebrew/bin/ffmpeg -version"] = .success("ffmpeg version 7.1.1 Copyright\n")
        let found = inspector(runner, installed: [.baguette: "/opt/homebrew/bin/baguette", .bundletool: "/opt/homebrew/bin/bundletool",
                                                  .ffmpeg: "/opt/homebrew/bin/ffmpeg"])
        #expect(await found.status(of: .baguette).version == "0.6.0")
        #expect(await found.status(of: .bundletool).version == "1.18.1")
        #expect(await found.status(of: .ffmpeg).version == "7.1.1")
    }

    @Test func `a tool that cannot say its version is still installed`() async {
        let runner = MockShellRunner()
        runner.responses["/opt/homebrew/bin/bundletool version"] = .failure(ShellError(command: "bundletool", exitCode: 1, stderr: "no java"))
        let status = await inspector(runner, installed: [.bundletool: "/opt/homebrew/bin/bundletool"]).status(of: .bundletool)
        #expect(status.state == .ready)
        #expect(status.version == nil)
        #expect(status.summary == "Installed")
    }

    @Test func `a Baguette older than the one Deckhand needs is too old and offers the upgrade`() {
        let status = ToolStatus(tool: .baguette, path: "/opt/homebrew/bin/baguette", version: "0.5.2")
        #expect(status.state == .tooOld(minimum: "0.6.0"))
        #expect(status.command == "brew upgrade baguette")
    }

    @Test func `the model lists every tool, with what is installed and nothing asked of the network`() async {
        let runner = MockShellRunner()
        runner.responses["/b --version"] = .success("0.6.0")
        let model = await ToolSetupModel(inspector: inspector(runner, installed: [.baguette: "/b"]))
        await model.refresh()
        let tools = await model.statuses
        #expect(tools.map(\.tool) == OptionalTool.allCases)
        #expect(await model.status(of: .baguette)?.state == .ready)
        #expect(await model.status(of: .ffmpeg)?.state == .missing)
        #expect(runner.commands == ["/b --version"])
    }

    @Test func `a Baguette of the minimum version is ready`() {
        #expect(ToolStatus(tool: .baguette, path: "/b", version: "0.6.0").state == .ready)
        #expect(ToolStatus(tool: .scrcpy, path: "/s", version: "1.0").state == .ready)
    }

    @Test func `a tool is looked for where it was pointed at, then where it was built, then in Homebrew's folders`() {
        let paths = OptionalTool.baguette.candidates(custom: "/Users/me/bin/baguette", environment: ["DECKHAND_BAGUETTE": "/tmp/build/baguette"])
        #expect(paths == ["/Users/me/bin/baguette", "/tmp/build/baguette", "/opt/homebrew/bin/baguette", "/usr/local/bin/baguette"])
        #expect(OptionalTool.ffmpeg.candidates(custom: nil, environment: [:]).suffix(2) == ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])
        #expect(OptionalTool.baguette.locate(custom: "/Users/me/bin/baguette", environment: [:], exists: { $0 == "/Users/me/bin/baguette" })
                == "/Users/me/bin/baguette")
    }
}

@Suite struct ToolSetupTerminalTests {
    private func model(_ runner: MockShellRunner, directory: String, homebrew: Bool = true) async -> ToolSetupModel {
        let inspector = ToolInspector(runner: runner, locate: { _ in nil }, locateBrew: { homebrew ? "/opt/homebrew/bin/brew" : nil })
        return await ToolSetupModel(inspector: inspector, runner: runner, scriptDirectory: directory)
    }

    private func scratch() throws -> String {
        let directory = NSTemporaryDirectory() + "deckhand-tools-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func `an install runs in the terminal with Homebrew named in full`() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = MockShellRunner()
        let model = await model(runner, directory: directory)

        await model.runInTerminal(ToolStatus(tool: .scrcpy, path: nil, version: nil), in: .terminal)

        #expect(await model.failure == nil)
        let opened = try #require(runner.commands.first { $0.hasPrefix("/usr/bin/open -a Terminal ") })
        let script = try #require(opened.split(separator: " ").last.map(String.init))
        let text = try String(contentsOfFile: script, encoding: .utf8)
        #expect(text.contains("'/opt/homebrew/bin/brew' install scrcpy") || text.contains("/opt/homebrew/bin/brew install scrcpy"))
    }

    @Test func `an upgrade is the command of a tool that is too old`() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let runner = MockShellRunner()
        let model = await model(runner, directory: directory)

        await model.runInTerminal(ToolStatus(tool: .baguette, path: "/b", version: "0.5.0"), in: .terminal)

        let script = try #require(runner.commands.first { $0.hasPrefix("/usr/bin/open") }?.split(separator: " ").last.map(String.init))
        #expect(try String(contentsOfFile: script, encoding: .utf8).contains("upgrade baguette"))
    }

    @Test func `without Homebrew nothing opens and the model says why`() async throws {
        let runner = MockShellRunner()
        let model = await model(runner, directory: NSTemporaryDirectory(), homebrew: false)

        await model.runInTerminal(ToolStatus(tool: .ffmpeg, path: nil, version: nil), in: .terminal)

        #expect(await model.failure?.contains("Homebrew") == true)
        #expect(runner.commands.isEmpty)
    }
}
