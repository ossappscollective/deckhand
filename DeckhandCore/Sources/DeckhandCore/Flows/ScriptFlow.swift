import Foundation
import JavaScriptCore

/// What a call of a tool of the app gave back to a script flow.
public struct ScriptCallOutcome: Sendable {
    public var value: JSONValue?
    /// The round trip, in milliseconds.
    public var milliseconds: Double
    /// Errors the app logged since its previous answer.
    public var logs: [JSONValue]
    /// Set when the call failed: what to say, and whether the app answered (the tool said no) or could not be reached.
    public var failure: (message: String, fromApp: Bool)?

    public init(value: JSONValue? = nil, milliseconds: Double, logs: [JSONValue] = [], failure: (message: String, fromApp: Bool)? = nil) {
        self.value = value
        self.milliseconds = milliseconds
        self.logs = logs
        self.failure = failure
    }
}

public struct ScriptFlowOptions: Sendable {
    /// A flow fails when the app logged an error while it ran.
    public var strict = false
    /// Do not run `bridge.restore` after the flow, to look at what it left.
    public var keep = false
    /// What `process.env` holds in the flow.
    public var env: [String: String] = [:]
    /// Scenarios to apply in addition to those the flow declares: a name, or `{ name, options }`.
    public var scenarios: [JSONValue] = []
    /// Seconds after which a flow that has not ended is given up.
    public var timeout: Double = 300

    public init(strict: Bool = false, keep: Bool = false, env: [String: String] = [:], scenarios: [JSONValue] = [], timeout: Double = 300) {
        self.strict = strict
        self.keep = keep
        self.env = env
        self.scenarios = scenarios
        self.timeout = timeout
    }
}

/// What a flow did.
public struct ScriptFlowRun: Sendable, Equatable {
    public enum Status: String, Sendable { case passed, failed, skipped }

    public var file: String
    public var name: String
    public var status: Status
    public var milliseconds: Double
    public var steps: Int
    public var errors: Int
    public var restoreErrors: [String]
    public var error: String?
    /// The table of steps, and what the flow printed, line by line.
    public var output: [String]
    /// The app stopped answering: the flows after it are skipped.
    public var unreachable: Bool

    public init(file: String, name: String, status: Status, milliseconds: Double = 0, steps: Int = 0, errors: Int = 0,
                restoreErrors: [String] = [], error: String? = nil, output: [String] = [], unreachable: Bool = false) {
        self.file = file
        self.name = name
        self.status = status
        self.milliseconds = milliseconds
        self.steps = steps
        self.errors = errors
        self.restoreErrors = restoreErrors
        self.error = error
        self.output = output
        self.unreachable = unreachable
    }
}

public struct ScriptFlowError: Error, LocalizedError, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Reads a flow file the way a module is: its `export`s become the properties of an object. JavaScriptCore runs scripts, not
/// modules, and a flow only exports a few things, so the exports are rewritten (and an `import` is refused: a flow talks to the app
/// through what it is given).
public enum ScriptFlowSource {
    public static func transform(_ source: String) throws -> String {
        var names: [String] = []
        var lines: [String] = []
        for line in source.components(separatedBy: "\n") {
            var text = line
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("import ") || trimmed.hasPrefix("import{") || trimmed.hasPrefix("import(") {
                throw ScriptFlowError("A flow cannot import: it gets call, step and expect, and the globals console, process.env, setTimeout and performance.")
            }
            if let match = text.firstMatch(of: /^(\s*)export\s+default\s+/) {
                text = String(match.1) + "__exports.default = " + text.dropFirst(match.0.count)
            } else if let match = text.firstMatch(of: /^(\s*)export\s+(const|let|var)\s+([A-Za-z_$][\w$]*)\s*=/) {
                text = "\(match.1)\(match.2) \(match.3) = __exports.\(match.3) =" + text.dropFirst(match.0.count)
            } else if let match = text.firstMatch(of: /^(\s*)export\s+((?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*))/) {
                names.append(String(match.3))
                text = "\(match.1)\(match.2)" + text.dropFirst(match.0.count)
            } else if let match = text.firstMatch(of: /^(\s*)export\s*\{([^}]*)\}\s*;?\s*$/) {
                let pairs = match.2.split(separator: ",").map { item -> String in
                    let parts = item.components(separatedBy: " as ").map { $0.trimmingCharacters(in: .whitespaces) }
                    return parts.count == 2 ? "\(parts[1]): \(parts[0])" : parts[0]
                }
                text = "\(match.1)Object.assign(__exports, { \(pairs.joined(separator: ", ")) });"
            }
            lines.append(text)
        }
        var body = lines.joined(separator: "\n")
        for name in names { body += "\n__exports.\(name) = \(name);" }
        return "(function (__exports) {\n" + body + "\n})"
    }
}

private final class JSBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class Finish: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Runs flow scripts in JavaScriptCore, on a queue of their own: each flow has a context of its own, and calls of tools go straight
/// to the app through `call`, with no HTTP and no JSON-RPC in between.
public final class ScriptFlowEngine: @unchecked Sendable {
    public typealias Caller = @Sendable (String, [JSONValue]) async -> ScriptCallOutcome

    private let queue = DispatchQueue(label: "deckhand.scriptflow")
    private let tools: [String]
    private let call: Caller

    /// `tools` are the names of the tools of the app, which a flow asks about (`bridge.tools()`).
    public init(tools: [String], call: @escaping Caller) {
        self.tools = tools
        self.call = call
    }

    public func run(source: String, file: String, options: ScriptFlowOptions = ScriptFlowOptions()) async -> ScriptFlowRun {
        let fallbackName = ((file as NSString).lastPathComponent as NSString).deletingPathExtension.replacingOccurrences(of: ".flow", with: "")
        let started = ContinuousClock.now
        let transformed: String
        do {
            transformed = try ScriptFlowSource.transform(source)
        } catch {
            return ScriptFlowRun(file: file, name: fallbackName, status: .failed, error: ErrorMessage.friendly(error))
        }
        var output: [String] = []
        let lines = Lines()
        let report: ScriptReport? = await withCheckedContinuation { (continuation: CheckedContinuation<ScriptReport?, Never>) in
            queue.async { [self] in
                let finish = Finish()
                let end: @Sendable (ScriptReport?) -> Void = { report in
                    if finish.first() { continuation.resume(returning: report) }
                }
                guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
                    end(ScriptReport(error: "JavaScriptCore is not available"))
                    return
                }
                var exception: String?
                context.exceptionHandler = { _, value in exception = value?.toString() }
                install(on: context, lines: lines, options: options, finished: finish)
                context.evaluateScript(ScriptFlowRuntime.source)
                guard let function = context.evaluateScript(transformed), exception == nil, !function.isUndefined else {
                    end(ScriptReport(error: "The flow does not parse: \(exception ?? "unknown error")"))
                    return
                }
                let exports = JSValue(newObjectIn: context)
                function.call(withArguments: [exports as Any])
                if let message = exception {
                    end(ScriptReport(error: "The flow failed to load: \(message)"))
                    return
                }
                let flowName = exports?.forProperty("name")?.isString == true ? exports?.forProperty("name")?.toString() : nil
                let scenarios = options.scenarios.map { $0.text }
                let optionsLiteral = "{ keep: \(options.keep), scenarios: [\(scenarios.joined(separator: ","))] }"
                guard let runner = context.objectForKeyedSubscript("__runFlow"), let flow = exports,
                      let promise = runner.call(withArguments: [flow, context.evaluateScript("(\(optionsLiteral))") as Any]) else {
                    end(ScriptReport(error: "The flow could not start: \(exception ?? "no runner")"))
                    return
                }
                let done: @convention(block) (String) -> Void = { json in
                    var report = (try? JSONDecoder().decode(ScriptReport.self, from: Data(json.utf8))) ?? ScriptReport(error: "The flow gave no result")
                    report.name = flowName
                    end(report)
                }
                promise.invokeMethod("then", withArguments: [done as Any])
                queue.asyncAfter(deadline: .now() + options.timeout) {
                    end(ScriptReport(name: flowName, error: "The flow did not end in \(Int(options.timeout)) seconds", unreachable: true))
                }
            }
        }
        output = lines.snapshot()
        let elapsed = ContinuousClock.now - started
        let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        guard let report else {
            return ScriptFlowRun(file: file, name: fallbackName, status: .failed, milliseconds: milliseconds, error: "The flow gave no result", output: output)
        }
        var reasons: [String] = []
        if let error = report.error { reasons.append(error) }
        if !report.restoreErrors.isEmpty { reasons.append("restore failed: " + report.restoreErrors.joined(separator: "; ")) }
        if options.strict, report.errors > 0 { reasons.append("the app logged \(report.errors) error\(report.errors == 1 ? "" : "s")") }
        return ScriptFlowRun(file: file, name: report.name ?? fallbackName, status: reasons.isEmpty ? .passed : .failed, milliseconds: milliseconds,
                             steps: report.steps, errors: report.errors, restoreErrors: report.restoreErrors,
                             error: reasons.isEmpty ? nil : reasons.joined(separator: "; "), output: output, unreachable: report.unreachable)
    }

    private struct ScriptReport: Codable {
        var name: String?
        var steps = 0
        var errors = 0
        var restoreErrors: [String] = []
        var error: String?
        var unreachable = false

        init(name: String? = nil, error: String? = nil, unreachable: Bool = false) {
            self.name = name
            self.error = error
            self.unreachable = unreachable
        }
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        func snapshot() -> [String] { lock.withLock { lines } }
    }

    /// The functions a flow gets from the native side.
    private func install(on context: JSContext, lines: Lines, options: ScriptFlowOptions, finished: Finish) {
        let queue = queue
        let call = call
        let print: @convention(block) (String) -> Void = { line in lines.add(line) }
        let now: @convention(block) () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
        let startTimer: @convention(block) (Double, JSValue) -> Void = { milliseconds, callback in
            let box = JSBox(callback)
            queue.asyncAfter(deadline: .now() + max(0, milliseconds) / 1000) { _ = box.value.call(withArguments: []) }
        }
        let callTool: @convention(block) (String, String, JSValue, JSValue) -> Void = { tool, argsJSON, resolve, reject in
            let args = (try? JSONDecoder().decode([JSONValue].self, from: Data(argsJSON.utf8))) ?? []
            let resolve = JSBox(resolve), reject = JSBox(reject)
            Task {
                let outcome = await call(tool, args)
                queue.async {
                    if let failure = outcome.failure {
                        let json: JSONValue = ["error": .string(failure.message), "fromApp": .bool(failure.fromApp), "logs": .array(outcome.logs)]
                        _ = reject.value.call(withArguments: [json.text])
                    } else {
                        var answer: [String: JSONValue] = ["ms": .double(outcome.milliseconds), "logs": .array(outcome.logs)]
                        if let value = outcome.value { answer["value"] = value }
                        _ = resolve.value.call(withArguments: [JSONValue.object(answer).text])
                    }
                }
            }
        }
        context.setObject(print, forKeyedSubscript: "__print" as NSString)
        context.setObject(now, forKeyedSubscript: "__now" as NSString)
        context.setObject(startTimer, forKeyedSubscript: "__startTimer" as NSString)
        context.setObject(callTool, forKeyedSubscript: "__call" as NSString)
        context.setObject(options.env, forKeyedSubscript: "__env" as NSString)
        context.setObject(tools, forKeyedSubscript: "__tools" as NSString)
    }
}

/// Finds and runs flow files.
public enum ScriptFlows {
    /// A flow file, or the `*.flow.mjs` files of a directory in name order.
    public static func files(at path: String) throws -> [URL] {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ScriptFlowError("\(path) does not exist.")
        }
        guard isDirectory.boolValue else { return [url] }
        let found = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".flow.mjs") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !found.isEmpty else { throw ScriptFlowError("No flow in \(path): a directory is searched for *.flow.mjs.") }
        return found
    }

    /// Runs flows in order. A flow that cannot be reached after the app stopped answering is skipped, and with `bail` so is every flow
    /// after a failed one.
    public static func run(_ flows: [(file: String, source: String)], engine: ScriptFlowEngine, options: ScriptFlowOptions, bail: Bool) async -> [ScriptFlowRun] {
        var runs: [ScriptFlowRun] = []
        var unreachable = false
        for flow in flows {
            let name = ((flow.file as NSString).lastPathComponent as NSString).deletingPathExtension.replacingOccurrences(of: ".flow", with: "")
            if unreachable {
                runs.append(ScriptFlowRun(file: flow.file, name: name, status: .skipped, error: "skipped: the app stopped answering in an earlier flow"))
            } else if bail, runs.contains(where: { $0.status == .failed }) {
                runs.append(ScriptFlowRun(file: flow.file, name: name, status: .skipped, error: "skipped: an earlier flow failed (--bail)"))
            } else {
                let run = await engine.run(source: flow.source, file: flow.file, options: options)
                if run.unreachable { unreachable = true }
                runs.append(run)
            }
        }
        return runs
    }

    /// The table of each flow, and a line for each flow when there are several.
    public static func report(_ runs: [ScriptFlowRun]) -> String {
        var lines: [String] = []
        for run in runs {
            if runs.count > 1 { lines.append("\n\(run.name)") }
            lines += run.output
            if run.status == .failed, let error = run.error { lines.append("   FAILED: \(error)") }
            if run.status == .skipped, let error = run.error { lines.append("   \(error)") }
        }
        if runs.count > 1 {
            let passed = runs.filter { $0.status == .passed }.count
            let failed = runs.filter { $0.status == .failed }.count
            let skipped = runs.filter { $0.status == .skipped }.count
            lines.append("")
            for run in runs { lines.append("\(run.status == .passed ? "pass" : run.status == .failed ? "FAIL" : "skip")  \(run.name)  \(String(format: "%.0f", run.milliseconds)) ms") }
            lines.append("\(runs.count) flows: \(passed) passed" + (failed > 0 ? ", \(failed) failed" : "") + (skipped > 0 ? ", \(skipped) skipped" : ""))
        }
        return lines.joined(separator: "\n")
    }

    public static func passed(_ runs: [ScriptFlowRun]) -> Bool { runs.allSatisfy { $0.status == .passed } }
}
