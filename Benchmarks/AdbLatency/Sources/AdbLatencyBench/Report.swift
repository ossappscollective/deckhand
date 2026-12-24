import Foundation

/// The report: a markdown pivot, and an HTML page of bar charts — one chart per operation, one bar per run.
/// The simulated runs answer "how bad would Wi-Fi feel"; only a real phone answers how it really is.
enum Report {
    /// The operations in reading order, with the title each chart and table row gets.
    static let order: [(id: String, title: String)] = [
        ("connect+stat", "Cold connection and first stat"),
        ("stat", "Warm stat"),
        ("stat-miss", "Stat of a missing path"),
        ("readdir-200", "Listing a 200-file folder"),
        ("read-64kb", "Reading a 64 KiB file whole"),
        ("finder-open-200", "Finder folder open: list + 200 stats"),
        ("range-recv-discard", "Ranged read: sync RECV, discard to the offset"),
        ("range-exec-socket", "Ranged read: exec dd over the server socket"),
        ("range-exec-cli", "Ranged read: shelling out to adb exec-out"),
        ("spawn-cli", "One adb CLI process alone"),
        ("quicklook-scrub", "QuickLook scrub: 20 × 256 KiB reads"),
        ("throughput-recv", "Throughput: sync RECV"),
        ("throughput-pull", "Throughput: adb pull"),
    ]

    static let palette = ["#4da3ff", "#ffb454", "#69db83", "#ff7597", "#c792ea", "#4dd0c4"]

    // MARK: markdown

    static func markdown(_ runs: [RunResult]) -> String {
        var lines: [String] = []
        lines.append("# adb latency benchmark")
        lines.append("")
        for run in runs {
            var description = "- \(run.label): \(run.serial), \(run.transport)"
            if let simulation = run.simulated {
                description += " (simulated: rtt +\(simulation.rttMs) ms"
                if let bandwidth = simulation.bwMiBps { description += ", \(bandwidth) MiB/s" }
                description += ")"
            }
            lines.append(description)
        }
        if let first = runs.first {
            lines.append("- host: \(first.host), adb \(first.adbVersion.split(separator: "\n").first ?? "?"), started \(first.started)")
        }
        lines.append("")
        lines.append("p50 with p95 in brackets.")
        lines.append("")
        var header = "| op |"
        for run in runs { header += " \(run.label) |" }
        lines.append(header)
        lines.append("|" + String(repeating: "---|", count: runs.count + 1))
        for (id, title) in order {
            let unit = runs.compactMap { $0.op(id)?.unit }.first ?? ""
            var row = "| \(title) |"
            for run in runs {
                if let op = run.op(id) {
                    if let failure = op.error {
                        row += " — (\(brief(failure))) |"
                    } else {
                        row += " \(value(op.summary.p50, unit: unit)) (\(value(op.summary.p95, unit: unit))) |"
                    }
                } else {
                    row += " — |"
                }
            }
            lines.append(row)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: html

    static func html(_ runs: [RunResult]) -> String {
        var meta: [String] = []
        for run in runs {
            var description = "\(run.label) — \(run.serial), \(run.transport)"
            if let simulation = run.simulated {
                description += "; simulated rtt +\(simulation.rttMs) ms"
                if let bandwidth = simulation.bwMiBps { description += ", \(bandwidth) MiB/s" }
            }
            meta.append("<li>\(escape(description))</li>")
        }
        let host = runs.first.map { "\($0.host), adb \($0.adbVersion.split(separator: "\n").first ?? "?")" } ?? ""

        var body = ""
        for (id, title) in order {
            let present = runs.filter { run in run.op(id).map { $0.error == nil } ?? false }
            guard !present.isEmpty else { continue }
            let unit = present.compactMap { $0.op(id)?.unit }.first ?? ""
            let note = present.compactMap { $0.op(id)?.note }.first ?? ""
            let maxValue = present.compactMap { $0.op(id)?.summary.p50 }.max() ?? 1
            var chart = "<section><h2>\(escape(title))</h2><p class=\"note\">\(escape(note))</p>"
            for run in present {
                guard let op = run.op(id), op.error == nil else { continue }
                let width = max(1.5, op.summary.p50 / maxValue * 100)
                chart += "<div class=\"row\"><span class=\"label\">\(escape(run.label))</span>"
                    + "<div class=\"track\"><div class=\"bar\" style=\"width:\(String(format: "%.1f", width))%;"
                    + "background:\(color(of: run, in: runs))\"></div></div>"
                    + "<span class=\"number\">\(value(op.summary.p50, unit: unit))"
                    + " <span class=\"dim\">· p95 \(value(op.summary.p95, unit: unit))</span></span></div>"
            }
            body += chart + "</section>"
        }

        var table = "<table><tr><th>op</th>"
        for run in runs { table += "<th>\(escape(run.label))</th>" }
        table += "</tr>"
        for (id, title) in order {
            let unit = runs.compactMap { $0.op(id)?.unit }.first ?? ""
            var row = "<tr><td>\(escape(title))</td>"
            for run in runs {
                if let op = run.op(id) {
                    if let failure = op.error {
                        row += "<td class=\"dim\">\(escape(brief(failure)))</td>"
                    } else {
                        row += "<td>\(value(op.summary.p50, unit: unit)) <span class=\"dim\">(\(value(op.summary.p95, unit: unit)))</span></td>"
                    }
                } else {
                    row += "<td>—</td>"
                }
            }
            table += row + "</tr>"
        }
        table += "</table>"

        return """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8"><meta name="color-scheme" content="dark">
        <title>adb latency benchmark</title>
        <style>
        body{font:14px -apple-system,sans-serif;max-width:960px;margin:2rem auto;padding:0 1.2rem;color:#e8e8ed;background:#1c1c1e}
        h1{font-size:1.25rem;margin-bottom:.2rem}
        h2{font-size:.95rem;margin:.4rem 0}
        .meta{color:#98989d;font-size:.8rem;line-height:1.5}
        .meta ul{margin:.2rem 0;padding-left:1.1rem}
        section{margin:1.6rem 0;padding:1rem 0;border-top:1px solid #323234}
        .note{color:#98989d;font-size:.78rem;margin:.1rem 0 .6rem}
        .row{display:flex;align-items:center;gap:.7rem;height:1.6rem}
        .label{width:240px;text-align:right;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:#c7c7cc;font-size:.8rem}
        .track{flex:1;background:#2c2c2e;border-radius:4px;height:1.1rem}
        .bar{height:100%;border-radius:4px;min-width:2px}
        .number{color:#e8e8ed;font-variant-numeric:tabular-nums;font-size:.78rem;white-space:nowrap}
        .dim{color:#98989d}
        details{margin:2rem 0}summary{cursor:pointer;color:#98989d;font-size:.85rem}
        table{border-collapse:collapse;font-size:.76rem;margin-top:.6rem}
        td,th{padding:.25rem .7rem;border-bottom:1px solid #323234;text-align:left;font-variant-numeric:tabular-nums}
        </style></head><body>
        <h1>adb latency benchmark</h1>
        <div class="meta">\(host)
        <ul>\(meta.joined())</ul>
        Simulated runs add the named round trip and bandwidth inside the sync client: the protocol work and the
        bytes are real, the link is not. Plug a phone in and run <code>run-bench.sh</code> again for the real thing.</div>
        \(body)
        <details open><summary>all numbers (p50, p95 in brackets)</summary>\(table)</details>
        </body></html>
        """
    }

    // MARK: formatting

    static func value(_ number: Double, unit: String) -> String {
        switch unit {
        case "µs": return number >= 10_000 ? String(format: "%.1f ms", number / 1000) : String(format: "%.0f µs", number)
        case "ms": return number >= 1000 ? String(format: "%.2f s", number / 1000) : String(format: "%.2f ms", number)
        case "s": return String(format: "%.2f s", number)
        case "MiB/s": return String(format: "%.1f MiB/s", number)
        default: return String(format: "%.2f", number)
        }
    }

    private static func color(of run: RunResult, in runs: [RunResult]) -> String {
        let index = runs.firstIndex { $0.label == run.label } ?? 0
        return palette[index % palette.count]
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// One short line out of a failure message, for a table cell.
    private static func brief(_ message: String) -> String {
        let first = message.split(separator: "\n").first.map(String.init) ?? message
        return first.count > 44 ? String(first.prefix(41)) + "…" : first
    }
}
