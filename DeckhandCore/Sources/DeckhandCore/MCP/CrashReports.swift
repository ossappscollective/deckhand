import Foundation

public struct CrashReport: Equatable, Sendable {
    public var app: String
    public var time: Date?
    /// What happened: the exception and signal, the Java exception, or the ANR.
    public var summary: String
    /// The top of the stack of the thread that crashed.
    public var frames: [String]
}

/// What an app that crashed left behind.
public enum CrashReports {
    public static let defaultDirectory = NSHomeDirectory() + "/Library/Logs/DiagnosticReports"

    /// The `.ips` reports of apps of one simulator written since `since`, the latest first. The Mac keeps them all together: a
    /// report says which simulator by the path of the program that crashed.
    public static func ios(udid: String, since: Date, limit: Int, directory: String = defaultDirectory) -> [CrashReport] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: directory)) ?? []
        var found: [(date: Date, report: CrashReport)] = []
        for name in names where name.hasSuffix(".ips") {
            let path = "\(directory)/\(name)"
            guard let modified = (try? manager.attributesOfItem(atPath: path))?[.modificationDate] as? Date, modified >= since,
                  let report = parse(ips: path, udid: udid, fallbackDate: modified) else { continue }
            found.append((report.time ?? modified, report))
        }
        return found.sorted { $0.date > $1.date }.prefix(limit).map(\.report)
    }

    static func parse(ips path: String, udid: String, fallbackDate: Date) -> CrashReport? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), let newline = text.firstIndex(of: "\n"),
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
              let procPath = body["procPath"] as? String, procPath.contains("/Devices/\(udid)/") else { return nil }
        var parts: [String] = []
        if let exception = body["exception"] as? [String: Any] {
            parts.append([exception["type"], exception["signal"]].compactMap { $0 as? String }.joined(separator: " "))
            if let subtype = exception["subtype"] as? String { parts.append(subtype) }
        }
        if let termination = body["termination"] as? [String: Any] {
            let reason = [termination["namespace"], termination["indicator"]].compactMap { $0 as? String }.joined(separator: ": ")
            if !reason.isEmpty { parts.append(reason) }
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faulting = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { $0["triggered"] as? Bool == true }
        let frames: [String] = (faulting?["frames"] as? [[String: Any]] ?? []).prefix(10).map { frame in
            let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
            let symbol = frame["symbol"] as? String ?? "(no symbol)"
            let source = (frame["sourceFile"] as? String).map { " (\($0):\(frame["sourceLine"] as? Int ?? 0))" } ?? ""
            return "\(image)  \(symbol)\(source)"
        }
        return CrashReport(app: body["procName"] as? String ?? (procPath as NSString).lastPathComponent, time: fallbackDate,
                           summary: parts.filter { !$0.isEmpty }.joined(separator: " · "), frames: frames)
    }

    /// The crashes in an Android device's crash buffer (`logcat -b crash`) and the ANRs in its events buffer.
    public static func android(crashLog: String, events: String) -> [CrashReport] {
        var reports: [CrashReport] = []
        var current: CrashReport?
        func finish() { if let current { reports.append(current) } }
        for rawLine in crashLog.split(whereSeparator: \.isNewline) {
            // `12-05 23:00:01.123  1234  1234 E AndroidRuntime: …`: the message follows the tag
            guard let tag = rawLine.range(of: ": ") else { continue }
            let message = rawLine[tag.upperBound...].trimmingCharacters(in: .whitespaces)
            if message.hasPrefix("FATAL EXCEPTION") {
                finish()
                current = CrashReport(app: "?", time: nil, summary: "", frames: [])
            } else if message.hasPrefix("Fatal signal") {
                finish()
                current = CrashReport(app: "?", time: nil, summary: message, frames: [])
            } else if var report = current {
                if message.hasPrefix("Process: ") {
                    report.app = message.dropFirst("Process: ".count).split(separator: ",").first.map(String.init) ?? "?"
                } else if message.hasPrefix("at "), report.frames.count < 10 {
                    report.frames.append(String(message.dropFirst(3)))
                } else if message.hasPrefix("#"), report.frames.count < 10 {
                    report.frames.append(message)
                } else if report.summary.isEmpty, !message.isEmpty, !message.hasPrefix("Caused by"), report.app != "?" || message.contains("Exception") {
                    report.summary = message
                } else if message.hasPrefix("Caused by"), report.frames.isEmpty {
                    report.summary += " · " + message
                }
                current = report
            }
        }
        finish()
        // `am_anr: [0,1234,com.example.app,949906118,Input dispatching timed out …]`
        for line in events.split(whereSeparator: \.isNewline) where line.contains("am_anr") {
            guard let open = line.firstIndex(of: "["), let close = line.lastIndex(of: "]") else { continue }
            let fields = line[line.index(after: open)..<close].split(separator: ",", maxSplits: 4).map(String.init)
            if fields.count >= 5 { reports.append(CrashReport(app: fields[2], time: nil, summary: "ANR: \(fields[4])", frames: [])) }
        }
        return reports
    }
}
