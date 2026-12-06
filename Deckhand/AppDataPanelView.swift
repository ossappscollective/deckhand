import AppKit
import DeckhandCore
import SwiftUI
import UniformTypeIdentifiers

enum AppDataReader {
    static let service = AppDataService(locateSDK: { Preferences.locateSDK() })
}

/// The storage of an app on the selected device: its files, its preferences and its SQLite databases.
struct AppDataPanelView: View {
    let device: Device
    let model: AppDataViewModel
    let kind: Binding<PanelKind>
    let isFull: Bool
    let onToggleFull: () -> Void
    let onClose: () -> Void

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            header
            Divider()
            if let reason = model.unavailable(for: device) {
                note(reason)
            } else if model.app == nil {
                note(model.apps.isEmpty ? "Reading the apps…" : "Choose an app to look into its storage. Android only allows a debug build of an app.")
            } else {
                if let message = model.error { errorBar(message) }
                switch model.section {
                case .files: FilesSection(model: model)
                case .preferences: PreferencesSection(model: model)
                case .database: DatabaseSection(model: model)
                }
            }
        }
        .background(.background)
        .task(id: "\(device.id)-\(device.state)") { model.follow(device) }
    }

    private var header: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                PanelKindPicker(kind: kind)
                if model.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                PanelHeaderButton(symbol: "arrow.clockwise", help: "Read again") { model.reload() }
                Divider().frame(height: 14)
                PanelHeaderButton(symbol: isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                  help: isFull ? "Show the tools again" : "Use the whole right panel", action: onToggleFull)
                PanelHeaderButton(symbol: "xmark", help: "Close", action: onClose)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            HStack(spacing: 8) {
                Menu {
                    ForEach(model.apps) { app in
                        Button {
                            model.app = app.id
                        } label: {
                            Text(app.name == app.id ? app.id : "\(app.name) — \(app.id)")
                            if model.app == app.id { Image(systemName: "checkmark") }
                        }
                    }
                } label: {
                    Text(currentApp).lineLimit(1).truncationMode(.middle)
                }
                .menuStyle(.button).controlSize(.small).frame(maxWidth: 220)
                .disabled(model.apps.isEmpty)
                if model.app != nil {
                    Picker("", selection: $model.section) {
                        ForEach(AppDataViewModel.Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
    }

    private var currentApp: String {
        guard let id = model.app else { return "Choose an app" }
        return model.apps.first { $0.id == id }?.name ?? id
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorBar(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).textSelection(.enabled)
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.orange.opacity(0.12))
    }
}

// MARK: Files

/// What a drag of a file out of the panel carries: the copy is made when it is dropped.
private struct AppDataFile: Transferable {
    let fetch: @Sendable () async throws -> URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(try await item.fetch(), allowAccessingOriginalFile: false)
        }
    }
}

private struct FilesSection: View {
    let model: AppDataViewModel
    @State private var pendingDelete: AppDataEntry?
    @State private var dropTarget: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                breadcrumb
                Divider()
                list
                if let activity = model.activity {
                    Divider()
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(activity + "…")
                        Spacer()
                    }
                    .font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 3)
                }
            }
            if let preview = model.preview {
                Divider()
                previewPane(preview)
            }
        }
        .confirmationDialog(pendingDelete.map { "Delete \($0.name)?" } ?? "", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
            Button("Delete", role: .destructive) { if let entry = pendingDelete { model.delete(entry) } }
        } message: {
            Text((pendingDelete?.isDirectory == true ? "The folder and everything in it" : "The file") + " is removed from the app's storage. This cannot be undone.")
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.entries) { entry in
                    row(entry)
                        .background(rowBackground(entry))
                        .contentShape(Rectangle())
                        .onTapGesture { model.open(entry) }
                        .draggable(dragItem(entry))
                        .dropDestination(for: URL.self) { urls, _ in
                            guard entry.isDirectory else { return false }
                            model.upload(urls.filter(\.isFileURL), into: entry.path)
                            return true
                        } isTargeted: { dropTarget = $0 ? entry.path : (dropTarget == entry.path ? nil : dropTarget) }
                        .contextMenu { menu(entry) }
                }
                if model.entries.isEmpty && !model.isLoading {
                    Text("Empty. Drop files here to copy them in.").font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // a drop on the list rather than on a folder goes in the folder shown
        .dropDestination(for: URL.self) { urls, _ in
            model.upload(urls.filter(\.isFileURL))
            return true
        }
    }

    private func rowBackground(_ entry: AppDataEntry) -> Color {
        if dropTarget == entry.path { return Color.accentColor.opacity(0.3) }
        return model.preview?.path == entry.path ? Color.accentColor.opacity(0.18) : .clear
    }

    private func dragItem(_ entry: AppDataEntry) -> AppDataFile {
        let fetch = model.exporter(for: entry)
        return AppDataFile(fetch: fetch ?? { throw AppDataError.failed("Nothing to copy.") })
    }

    @ViewBuilder
    private func menu(_ entry: AppDataEntry) -> some View {
        Button(entry.isDirectory ? "Open" : "Show Content") { model.open(entry) }
        Button("Save To…") { save(entry) }
        if model.canWrite {
            Button("Show in Finder") {
                Task { if let path = await model.hostPath(of: entry) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
            }
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.path, forType: .string)
        }
        Divider()
        Button("Delete…", role: .destructive) { pendingDelete = entry }
    }

    /// A file asks for a name, a folder for where to put its copy.
    private func save(_ entry: AppDataEntry) {
        if entry.isDirectory {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Save Here"
            if panel.runModal() == .OK, let folder = panel.url { model.save(entry, to: folder.appendingPathComponent(entry.name)) }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = entry.name
            if panel.runModal() == .OK, let url = panel.url { model.save(entry, to: url) }
        }
    }

    private func previewPane(_ preview: (path: String, text: String)) -> some View {
        let entry = model.entries.first { $0.path == preview.path }
        return VStack(spacing: 0) {
            HStack {
                Text(preview.path).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.head)
                Spacer()
                if let entry {
                    PanelHeaderButton(symbol: "square.and.arrow.down", help: "Save a copy on this Mac") { save(entry) }
                    PanelHeaderButton(symbol: "trash", help: "Delete the file", tint: .red) { pendingDelete = entry }
                }
                PanelHeaderButton(symbol: "doc.on.doc", help: "Copy the text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(preview.text, forType: .string)
                }
                PanelHeaderButton(symbol: "xmark", help: "Close the file") { model.closePreview() }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Text(preview.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }
        .frame(minWidth: 220)
    }

    private var breadcrumb: some View {
        HStack(spacing: 4) {
            Button { model.go(to: "") } label: { Image(systemName: "house") }.buttonStyle(.plain).help("The top of the app's storage")
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                Button(part) { model.go(to: parts[...index].joined(separator: "/")) }.buttonStyle(.plain)
            }
            Spacer()
            Button {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                panel.prompt = "Copy In"
                if panel.runModal() == .OK { model.upload(panel.urls) }
            } label: { Image(systemName: "plus") }
                .buttonStyle(.plain).help("Copy files or folders from this Mac into this folder (or drop them on the list)")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    private var parts: [String] { model.path.split(separator: "/").map(String.init) }

    private func row(_ entry: AppDataEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc").foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 16)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let size = entry.size {
                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)).foregroundStyle(.secondary)
            }
            if let modified = entry.modified {
                Text(modified, format: .dateTime.month(.abbreviated).day().hour().minute()).foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 3)
    }
}

// MARK: Preferences

private struct PreferencesSection: View {
    let model: AppDataViewModel
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search keys and values", text: $search).textFieldStyle(.roundedBorder).controlSize(.small).padding(6)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(shown) { preference in
                        PreferenceRow(preference: preference, model: model)
                        Divider().opacity(0.4)
                    }
                    if shown.isEmpty && !model.isLoading {
                        Text(model.preferences.isEmpty ? "This app has no preferences yet." : "No match.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).padding(10)
                    }
                }
            }
            Divider()
            Text("A change is written to the app's preferences file. The app reads it when it starts again.")
                .font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
        }
    }

    private var shown: [AppPreference] {
        search.isEmpty ? model.preferences
            : model.preferences.filter { $0.key.localizedCaseInsensitiveContains(search) || $0.value.localizedCaseInsensitiveContains(search) }
    }
}

private struct PreferenceRow: View {
    let preference: AppPreference
    let model: AppDataViewModel
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 8) {
            Text(preference.key).lineLimit(1).truncationMode(.middle).frame(width: 190, alignment: .leading)
            Text(preference.kind.rawValue).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
            if preference.kind == .bool {
                Toggle("", isOn: Binding(get: { preference.value == "true" }, set: { model.set(preference, to: $0 ? "true" : "false") }))
                    .labelsHidden().controlSize(.small)
                Spacer()
            } else if preference.isEditable {
                TextField("", text: $draft).textFieldStyle(.roundedBorder).controlSize(.small)
                    .onSubmit { if draft != preference.value { model.set(preference, to: draft) } }
            } else {
                Text(preference.value).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                Spacer()
            }
            if let source = preference.source { Text(source).foregroundStyle(.tertiary).lineLimit(1) }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10).padding(.vertical, 3)
        .onAppear { draft = preference.value }
        .onChange(of: preference.value) { _, value in draft = value }
        .contextMenu {
            Button("Copy the value") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(preference.value, forType: .string)
            }
            Button("Delete", role: .destructive) { model.delete(preference) }
        }
    }
}

// MARK: Database

private struct DatabaseSection: View {
    let model: AppDataViewModel

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Database", selection: $model.database) {
                    ForEach(model.databases) { Text($0.path).tag(String?.some($0.path)) }
                }
                .labelsHidden().controlSize(.small).frame(maxWidth: 260)
                .disabled(model.databases.isEmpty)
                .onChange(of: model.database) { _, _ in if model.database != nil { model.runQuery() } }
                TextField("SQL (empty lists the tables)", text: $model.sql).textFieldStyle(.roundedBorder).controlSize(.small)
                    .font(.system(size: 11, design: .monospaced))
                    .onSubmit { model.runQuery() }
                Button("Run") { model.runQuery() }.controlSize(.small).keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.database == nil)
                if model.canWrite {
                    Button("Run and change") { model.runQuery(allowWrites: true) }.controlSize(.small).disabled(model.database == nil)
                        .help("Lets the statement change the database. Quit the app first if it has the database open.")
                }
            }
            .padding(6)
            Divider()
            if model.databases.isEmpty && !model.isLoading {
                Text("No SQLite database in this app's storage.").font(.system(size: 11)).foregroundStyle(.secondary).padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let result = model.result {
                table(result)
            } else {
                Spacer()
            }
        }
    }

    private func table(_ result: DatabaseResult) -> some View {
        let listsTables = result.columns == ["name", "type"]
        return VStack(spacing: 0) {
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    Section {
                        ForEach(Array(result.rows.enumerated()), id: \.offset) { _, row in
                            cells(row, header: false)
                                .background(listsTables && row.last == "table" ? Color.accentColor.opacity(0.06) : .clear)
                                .onTapGesture(count: 2) { if listsTables, row.last == "table" || row.last == "view" { model.browse(table: row[0]) } }
                        }
                    } header: {
                        cells(result.columns, header: true).background(.bar)
                    }
                }
            }
            Divider()
            HStack {
                Text("\(result.rows.count) rows" + (result.isTruncated ? ", more were left out" : "")
                     + (listsTables ? " — double-click a table to browse it" : ""))
                Spacer()
            }
            .font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
        }
    }

    private func cells(_ values: [String], header: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(value).lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                    .foregroundStyle(header ? .primary : (value == "NULL" ? .tertiary : .primary))
                    .fontWeight(header ? .semibold : .regular)
                    .frame(width: 150, alignment: .leading).padding(.horizontal, 6)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.vertical, 3)
    }
}
