import AppKit
import DeckhandCore
import SwiftUI

/// What the context menu of a request can start: a rule made from it, or the request sent again. The panel that owns the sheets
/// puts these in the environment.
struct RuleActions {
    var mock: (HTTPFlow) -> Void = { _ in }
    var block: (HTTPFlow) -> Void = { _ in }
    var delay: (HTTPFlow) -> Void = { _ in }
    var mapToFile: (HTTPFlow) -> Void = { _ in }
    var repeatFlow: (HTTPFlow) -> Void = { _ in }
    var editAndRepeat: (HTTPFlow) -> Void = { _ in }
}

private struct RuleActionsKey: EnvironmentKey {
    static let defaultValue = RuleActions()
}

extension EnvironmentValues {
    var ruleActions: RuleActions {
        get { self[RuleActionsKey.self] }
        set { self[RuleActionsKey.self] = newValue }
    }
}

/// The address of a request as a rule pattern: the request itself, without its query when it has one, and everything after it.
func rulePattern(for flow: HTTPFlow) -> String { flow.urlString }

// MARK: The list

struct RulesPopover: View {
    let model: NetworkViewModel
    let onEdit: (NetworkRule) -> Void
    let onNew: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Rules").font(.headline)
                Spacer()
                Button("Add…", action: onNew).controlSize(.small)
                if !model.rules.isEmpty {
                    Button("Remove All", role: .destructive) { model.removeAllRules() }.controlSize(.small)
                }
            }
            Text("Requests of the devices being captured are tried against these, in order; the first that matches is answered, blocked or slowed down.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.rules.isEmpty {
                Text("No rules. Right-click a request to make one from it.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(model.rules) { rule in
                            HStack(alignment: .top, spacing: 8) {
                                Toggle("", isOn: Binding(get: { rule.isEnabled }, set: { value in
                                    var changed = rule
                                    changed.isEnabled = value
                                    model.updateRule(changed)
                                }))
                                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(rule.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Text("\(rule.method.map { $0 + " " } ?? "")\(rule.pattern)")
                                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                    Text("\(rule.actionSummary) · \(model.hits(of: rule)) used").font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Button { onEdit(rule) } label: { Image(systemName: "pencil") }.buttonStyle(.plain).help("Edit")
                                Button { model.removeRule(id: rule.id) } label: { Image(systemName: "trash") }.buttonStyle(.plain).help("Remove")
                            }
                            .padding(.vertical, 5)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 440)
    }
}

// MARK: One rule

struct RuleEditor: View {
    let initial: NetworkRule
    let save: (NetworkRule) -> Void
    @Environment(\.dismiss) private var dismiss

    private enum Kind: String, CaseIterable, Identifiable {
        case respond = "Respond with…", file = "Respond with a file", block = "Block", delay = "Delay"
        var id: String { rawValue }
    }

    @State private var name: String
    @State private var method: String
    @State private var pattern: String
    @State private var kind: Kind
    @State private var status: String
    @State private var contentType: String
    @State private var responseBody: String
    @State private var path: String
    @State private var milliseconds: String

    init(initial: NetworkRule, save: @escaping (NetworkRule) -> Void) {
        self.initial = initial
        self.save = save
        _name = State(initialValue: initial.name)
        _method = State(initialValue: initial.method ?? "")
        _pattern = State(initialValue: initial.pattern)
        var kind = Kind.respond, status = "200", contentType = "application/json", text = "", path = "", milliseconds = "1000"
        switch initial.action {
        case .respond(let response):
            status = String(response.status)
            contentType = response.headers.value(for: "Content-Type") ?? ""
            text = String(decoding: response.body, as: UTF8.self)
        case .mapLocal(let file, let code): kind = .file; path = file; status = String(code)
        case .block: kind = .block
        case .delay(let value): kind = .delay; milliseconds = String(value)
        }
        _kind = State(initialValue: kind)
        _status = State(initialValue: status)
        _contentType = State(initialValue: contentType)
        _responseBody = State(initialValue: text)
        _path = State(initialValue: path)
        _milliseconds = State(initialValue: milliseconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rule").font(.headline)
            Form {
                TextField("Name", text: $name, prompt: Text("Optional"))
                Picker("Method", selection: $method) {
                    Text("Any").tag("")
                    ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], id: \.self) { Text($0).tag($0) }
                }
                TextField("Address", text: $pattern, prompt: Text("https://api.example.com/v1/*"))
                    .font(.system(.body, design: .monospaced))
                Picker("Action", selection: $kind) { ForEach(Kind.allCases) { Text($0.rawValue).tag($0) } }
                switch kind {
                case .respond:
                    TextField("Status", text: $status).frame(width: 90)
                    TextField("Content type", text: $contentType)
                    TextEditor(text: $responseBody).font(.system(.body, design: .monospaced)).frame(height: 130)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                case .file:
                    HStack {
                        TextField("File", text: $path, prompt: Text("/path/to/response.json"))
                        Button("Choose…") { choose() }
                    }
                    TextField("Status", text: $status).frame(width: 90)
                case .block:
                    Text("The request fails as a dropped connection does.").foregroundStyle(.secondary)
                case .delay:
                    TextField("Milliseconds", text: $milliseconds).frame(width: 120)
                }
            }
            .formStyle(.columns)
            Text("* in the address stands for any text, ? for one character. Without a scheme it is matched against the host and what follows.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pattern.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 520)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.begin { response in
            if response == .OK, let url = panel.url { path = url.path }
        }
    }

    private func commit() {
        let action: NetworkRule.Action
        switch kind {
        case .respond:
            var headers: [HTTPHeader] = []
            if !contentType.isEmpty { headers.append(HTTPHeader("Content-Type", contentType)) }
            action = .respond(MockResponse(status: Int(status) ?? 200, headers: headers, body: Data(responseBody.utf8)))
        case .file: action = .mapLocal(path: path, status: Int(status) ?? 200)
        case .block: action = .block
        case .delay: action = .delay(milliseconds: max(Int(milliseconds) ?? 0, 0))
        }
        save(NetworkRule(id: initial.id, name: name, isEnabled: initial.isEnabled, method: method.isEmpty ? nil : method,
                         pattern: pattern.trimmingCharacters(in: .whitespaces), action: action))
        dismiss()
    }
}

// MARK: Sending a request again

struct RepeatEditor: View {
    let flow: HTTPFlow
    let send: (_ method: String, _ url: String, _ headers: [HTTPHeader], _ body: Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var method: String
    @State private var url: String
    @State private var headers: String
    @State private var requestBody: String

    init(flow: HTTPFlow, send: @escaping (String, String, [HTTPHeader], Data) -> Void) {
        self.flow = flow
        self.send = send
        _method = State(initialValue: flow.method)
        _url = State(initialValue: flow.urlString)
        _headers = State(initialValue: FlowFormatter.headersText(flow.requestHeaders))
        _requestBody = State(initialValue: String(decoding: FlowFormatter.requestBody(of: flow), as: UTF8.self))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Edit and Repeat").font(.headline)
            HStack {
                TextField("", text: $method).frame(width: 80).font(.system(.body, design: .monospaced))
                TextField("", text: $url).font(.system(.body, design: .monospaced))
            }
            Text("Headers").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $headers).font(.system(size: 11, design: .monospaced)).frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            Text("Body").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $requestBody).font(.system(size: 11, design: .monospaced)).frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
            Text("Sent from this Mac, not through the proxy; the answer is added to the list.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Send") {
                    let parsed: [HTTPHeader] = headers.split(whereSeparator: \.isNewline).compactMap { line in
                        guard let colon = line.firstIndex(of: ":") else { return nil }
                        return HTTPHeader(line[..<colon].trimmingCharacters(in: .whitespaces),
                                          line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                    }
                    send(method.trimmingCharacters(in: .whitespaces), url.trimmingCharacters(in: .whitespaces), parsed, Data(requestBody.utf8))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560)
    }
}
