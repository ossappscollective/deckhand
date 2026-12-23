import Foundation
import Testing
@testable import DeckhandCore

/// A fake app: the tools it has and what each one answers, and every call it got.
private final class FakeScriptApp: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls: [(tool: String, args: [JSONValue])] = []
    var answers: [String: @Sendable ([JSONValue]) -> ScriptCallOutcome] = [:]

    var calls: [String] { lock.withLock { storedCalls.map(\.tool) } }
    func args(of tool: String) -> [[JSONValue]] { lock.withLock { storedCalls.filter { $0.tool == tool }.map(\.args) } }

    var caller: ScriptFlowEngine.Caller {
        { [self] tool, args in
            lock.withLock { storedCalls.append((tool, args)) }
            if let answer = answers[tool] { return answer(args) }
            return ScriptCallOutcome(value: .null, milliseconds: 1)
        }
    }

    var toolNames: [String] { Array(answers.keys) }
}

private func ok(_ value: JSONValue? = nil, logs: [JSONValue] = []) -> @Sendable ([JSONValue]) -> ScriptCallOutcome {
    { _ in ScriptCallOutcome(value: value, milliseconds: 2.5, logs: logs) }
}

private func engine(_ app: FakeScriptApp, extra: [String] = []) -> ScriptFlowEngine {
    ScriptFlowEngine(tools: app.toolNames + extra, call: app.caller)
}

@Suite("Script flows")
struct ScriptFlowTests {
    @Test func readsTheExportsOfAFlowFile() throws {
        let transformed = try ScriptFlowSource.transform("""
            export const name = 'demo';
            export let scenarios = ['a'];
            export function helper() {}
            export default async ({ step }) => { await step('x', 't'); };
            export { name as flowName };
            """)
        #expect(transformed.contains("const name = __exports.name = 'demo'"))
        #expect(transformed.contains("let scenarios = __exports.scenarios = ['a']"))
        #expect(transformed.contains("__exports.default = async"))
        #expect(transformed.contains("__exports.helper = helper;"))
        #expect(transformed.contains("Object.assign(__exports, { flowName: name })"))
    }

    @Test func refusesAnImport() {
        #expect(throws: ScriptFlowError.self) { try ScriptFlowSource.transform("import fs from 'node:fs';\nexport default async () => {};") }
    }

    @Test func runsTheStepsOfAFlowAndPrintsTheTable() async throws {
        let app = FakeScriptApp()
        app.answers["screen.press"] = ok("pressed")
        app.answers["screen.waitFor"] = ok(true)
        let run = await engine(app).run(source: """
            export const name = 'two-steps';
            export default async ({ step, call, expect }) => {
                const first = await step('press the button', 'screen.press', 'Beta');
                if (first !== 'pressed') throw new Error('step returned ' + first);
                await call('screen.press', 'ignored by the table');
                await expect.text('Beta');
            };
            """, file: "/flows/two-steps.flow.mjs")
        #expect(run.status == .passed, "\(run.error ?? "")")
        #expect(run.name == "two-steps")
        #expect(run.steps == 2)
        #expect(app.calls == ["screen.press", "screen.press", "screen.waitFor"])
        #expect(app.args(of: "screen.press")[0] == ["Beta"])
        // expect.text is a waitFor with an options object
        #expect(app.args(of: "screen.waitFor")[0] == ["Beta", [:]])
        #expect(run.output.contains("01 " + "press the button".padding(toLength: 30, withPad: " ", startingAt: 0) + "     2.5 ms"))
        #expect(run.output.contains { $0.hasPrefix("02 expect text \"Beta\"") })
        #expect(run.output.contains { $0.hasPrefix("2 steps, 5.0 ms in calls") && $0.hasSuffix("(deckhand)") })
    }

    @Test func stepTakesTheArgumentsAsAListOrOneByOne() async throws {
        let app = FakeScriptApp()
        app.answers["t"] = ok()
        let run = await engine(app).run(source: """
            export default async ({ step }) => {
                await step('one by one', 't', 1, 'two', { three: 3 });
                await step('as a list', 't', [1, 'two']);
            };
            """, file: "/flows/args.flow.mjs")
        #expect(run.status == .passed, "\(run.error ?? "")")
        #expect(app.args(of: "t") == [[1, "two", ["three": 3]], [1, "two"]])
    }

    @Test func aFailedStepFailsTheFlowAndSaysWhatIsOnScreen() async throws {
        let app = FakeScriptApp()
        app.answers["screen.press"] = { _ in ScriptCallOutcome(milliseconds: 1, failure: ("no such element", true)) }
        app.answers["screen.snapshot"] = ok("@1 Label \"Hello\"\n@2 Button \"Go\"")
        app.answers["router.current"] = ok(["pathname": "/home"])
        let run = await engine(app).run(source: """
            export default async ({ step }) => { await step('press', 'screen.press', 'Nope'); };
            """, file: "/flows/failing.flow.mjs")
        #expect(run.status == .failed)
        #expect(run.error == "no such element")
        #expect(run.output.contains("   on screen:"))
        #expect(run.output.contains("     @2 Button \"Go\""))
        #expect(run.output.contains(#"   route: {"pathname":"/home"}"#))
    }

    @Test func restoresAfterAFlowThatFailed() async throws {
        let app = FakeScriptApp()
        app.answers["bridge.restore"] = ok(["settings": ["ok": true]])
        let run = await engine(app).run(source: "export default async () => { throw new Error('boom'); };", file: "/flows/boom.flow.mjs")
        #expect(run.status == .failed)
        #expect(run.error == "boom")
        #expect(app.calls == ["bridge.restore"])
        #expect(run.output.contains { $0.hasPrefix("01 restore") })
    }

    @Test func keepSkipsTheRestore() async throws {
        let app = FakeScriptApp()
        app.answers["bridge.restore"] = ok()
        let run = await engine(app).run(source: "export default async () => {};", file: "/flows/keep.flow.mjs", options: ScriptFlowOptions(keep: true))
        #expect(run.status == .passed)
        #expect(app.calls.isEmpty)
    }

    @Test func aRestorerThatFailedFailsTheRun() async throws {
        let app = FakeScriptApp()
        app.answers["bridge.restore"] = ok(["theme": ["error": "could not set it back"]])
        let run = await engine(app).run(source: "export default async () => {};", file: "/flows/restore.flow.mjs")
        #expect(run.status == .failed)
        #expect(run.restoreErrors == ["theme: could not set it back"])
        #expect(run.error?.contains("restore failed") == true)
    }

    @Test func aRestorerThatAnswersWithAPlainValueIsNotAFailure() async throws {
        let app = FakeScriptApp()
        // agent-bridge's network adapter answers `"net.restore": 0`, a string or null are as plain
        app.answers["bridge.restore"] = ok(["net.restore": 0, "note.restore": "nothing to undo", "gone.restore": .null])
        let run = await engine(app).run(source: "export default async () => {};", file: "/flows/plain.flow.mjs")
        #expect(run.restoreErrors.isEmpty)
        #expect(run.status == .passed)
    }

    @Test func strictFailsAFlowWhenTheAppLoggedAnError() async throws {
        let app = FakeScriptApp()
        app.answers["t"] = ok(nil, logs: [["level": "error", "message": "TypeError: x is undefined\nat y", "during": "t"]])
        let source = "export default async ({ step }) => { await step('log', 't'); };"
        let lenient = await engine(app).run(source: source, file: "/flows/a.flow.mjs")
        #expect(lenient.status == .passed)
        #expect(lenient.errors == 1)
        #expect(lenient.output.contains("   ! error during t: TypeError: x is undefined"))
        let strict = await engine(app).run(source: source, file: "/flows/a.flow.mjs", options: ScriptFlowOptions(strict: true))
        #expect(strict.status == .failed)
        #expect(strict.error == "the app logged 1 error")
    }

    @Test func expectResultMatchesLikeAgentBridge() async throws {
        let app = FakeScriptApp()
        app.answers["state"] = ok(["theme": "dark", "items": [1, 2], "n": 2, "nested": ["a": "x", "b": "y"]])
        let source = """
            export default async ({ expect }) => {
                await expect.result('state', [], { theme: /^(light|dark)$/, items: [1, 2], n: 2, nested: { a: 'x' } });
            };
            """
        #expect(await engine(app).run(source: source, file: "/flows/ok.flow.mjs").status == .passed)
        let wrong = await engine(app).run(source: "export default async ({ expect }) => { await expect.result('state', [], { theme: 'light' }); };", file: "/flows/no.flow.mjs")
        #expect(wrong.status == .failed)
        #expect(wrong.error?.hasPrefix("expected state to match {\"theme\":\"light\"}, got ") == true)
        // an array has to match to the item, a RegExp matches strings only
        let items = await engine(app).run(source: "export default async ({ expect }) => { await expect.result('state', [], { items: [1] }); };", file: "/flows/items.flow.mjs")
        #expect(items.status == .failed)
        let regexp = await engine(app).run(source: "export default async ({ expect }) => { await expect.result('state', [], { n: /2/ }); };", file: "/flows/regexp.flow.mjs")
        #expect(regexp.status == .failed)
    }

    @Test func expectGoneAndRouteUseTheTools() async throws {
        let app = FakeScriptApp()
        app.answers["screen.waitFor"] = ok(true)
        app.answers["router.current"] = ok(["pathname": "/settings"])
        let run = await engine(app).run(source: """
            export default async ({ expect }) => {
                await expect.gone('Gamma', { timeoutMs: 100 });
                await expect.route('/settings');
            };
            """, file: "/flows/gone.flow.mjs")
        #expect(run.status == .passed, "\(run.error ?? "")")
        #expect(app.args(of: "screen.waitFor") == [["Gamma", ["timeoutMs": 100, "gone": true]]])
        #expect(run.output.contains { $0.contains("expect route /settings") })
        let missed = await engine(app).run(source: "export default async ({ expect }) => { await expect.route('/home', { timeoutMs: 60 }); };", file: "/flows/route.flow.mjs")
        #expect(missed.status == .failed)
        #expect(missed.error == "expected route /home, got /settings")
    }

    @Test func aFlowCanWaitAndReadTheEnvironment() async throws {
        let app = FakeScriptApp()
        let run = await engine(app).run(source: """
            export default async ({ call }) => {
                const fast = process.env.BRIDGE_FLOW_ANIMATIONS === 'off';
                await new Promise((resolve) => setTimeout(resolve, 30));
                console.log('animations ' + (fast ? 'off' : 'on'));
            };
            """, file: "/flows/env.flow.mjs", options: ScriptFlowOptions(env: ["BRIDGE_FLOW_ANIMATIONS": "off"]))
        #expect(run.status == .passed, "\(run.error ?? "")")
        #expect(run.output.contains("animations off"))
        #expect(run.milliseconds >= 30)
    }

    @Test func scenariosAreAppliedFirstAndRestoredAfter() async throws {
        let app = FakeScriptApp()
        app.answers["scenario.apply"] = ok(["user": "Ada"])
        app.answers["bridge.restore"] = ok([:])
        let run = await engine(app).run(source: """
            export const scenario = 'signedIn';
            export default async ({ scenarios }) => { if (scenarios.signedIn.user !== 'Ada') throw new Error('not applied'); };
            """, file: "/flows/scenario.flow.mjs")
        #expect(run.status == .passed, "\(run.error ?? "")")
        #expect(app.calls == ["scenario.apply", "bridge.restore"])
        #expect(app.args(of: "scenario.apply") == [["signedIn"]])
    }

    @Test func aFlowThatDoesNotParseOrHasNoDefaultSaysSo() async throws {
        let app = FakeScriptApp()
        let broken = await engine(app).run(source: "export default async ( => {", file: "/flows/broken.flow.mjs")
        #expect(broken.status == .failed)
        #expect(broken.error?.hasPrefix("The flow does not parse") == true)
        let empty = await engine(app).run(source: "export const name = 'x';", file: "/flows/empty.flow.mjs")
        #expect(empty.status == .failed)
        #expect(empty.error?.contains("no default export") == true)
    }

    @Test func aFlowThatNeverEndsIsGivenUp() async throws {
        let app = FakeScriptApp()
        let run = await engine(app).run(source: "export default async () => { await new Promise(() => {}); };", file: "/flows/hang.flow.mjs",
                                        options: ScriptFlowOptions(timeout: 0.3))
        #expect(run.status == .failed)
        #expect(run.error == "The flow did not end in 0 seconds")
        #expect(run.unreachable)
    }

    @Test func severalFlowsRunInOrderAndBailStopsAtTheFirstFailure() async throws {
        let app = FakeScriptApp()
        let flows = [
            (file: "/f/a.flow.mjs", source: "export default async ({ step }) => { await step('a', 't'); };"),
            (file: "/f/b.flow.mjs", source: "export default async () => { throw new Error('b broke'); };"),
            (file: "/f/c.flow.mjs", source: "export default async ({ step }) => { await step('c', 't'); };")
        ]
        let all = await ScriptFlows.run(flows, engine: engine(app), options: ScriptFlowOptions(), bail: false)
        #expect(all.map(\.status) == [.passed, .failed, .passed])
        #expect(!ScriptFlows.passed(all))
        let bailed = await ScriptFlows.run(flows, engine: engine(app), options: ScriptFlowOptions(), bail: true)
        #expect(bailed.map(\.status) == [.passed, .failed, .skipped])
        #expect(bailed[2].error == "skipped: an earlier flow failed (--bail)")
        let report = ScriptFlows.report(bailed)
        #expect(report.contains("\nb\n"))
        #expect(report.contains("   FAILED: b broke"))
        #expect(report.contains("3 flows: 1 passed, 1 failed, 1 skipped"))
    }

    @Test func aDirectoryHoldsItsFlowsInNameOrder() throws {
        let directory = NSTemporaryDirectory() + "flows-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        for name in ["b.flow.mjs", "a.flow.mjs", "notes.txt", "c.test.mjs"] {
            try "x".write(toFile: directory + "/" + name, atomically: true, encoding: .utf8)
        }
        #expect(try ScriptFlows.files(at: directory).map(\.lastPathComponent) == ["a.flow.mjs", "b.flow.mjs"])
        #expect(try ScriptFlows.files(at: directory + "/a.flow.mjs").map(\.lastPathComponent) == ["a.flow.mjs"])
        #expect(throws: ScriptFlowError.self) { try ScriptFlows.files(at: directory + "/missing") }
    }
}
