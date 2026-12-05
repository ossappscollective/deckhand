import Foundation
import Observation

/// What the Data panel shows: the storage of one app of a device, as files, preferences or databases.
@MainActor
@Observable
public final class AppDataViewModel {
    public enum Section: String, CaseIterable, Sendable { case files = "Files", preferences = "Preferences", database = "Database" }

    public private(set) var device: Device?
    public private(set) var apps: [InstalledApp] = []
    public var app: String? { didSet { if app != oldValue { appChanged() } } }
    public var section = Section.files { didSet { if section != oldValue { Task { await load() } } } }
    public private(set) var path = ""
    public private(set) var entries: [AppDataEntry] = []
    public private(set) var preferences: [AppPreference] = []
    public private(set) var databases: [AppDataEntry] = []
    public var database: String? { didSet { if database != oldValue { result = nil } } }
    public var sql = ""
    public private(set) var result: DatabaseResult?
    /// A file that was opened: its text, or a note on what it is.
    public private(set) var preview: (path: String, text: String)?
    public private(set) var isLoading = false
    public private(set) var error: String?

    private let service: AppDataService
    private var generation = 0

    public init(service: AppDataService) { self.service = service }

    /// What the panel can say about a device before anything is read.
    public func unavailable(for device: Device) -> String? {
        if device.state != .running { return "Start \(device.name) to look into its apps." }
        if device.isPhysical {
            return device.platform == .ios ? "An iPhone or iPad keeps its apps' files out of reach." : nil
        }
        return nil
    }

    public func follow(_ device: Device) {
        guard self.device?.id != device.id || self.device?.state != device.state else { return }
        self.device = device
        apps = []
        app = nil
        error = nil
        guard unavailable(for: device) == nil else { return }
        Task {
            do {
                apps = try await service.installedApps(on: device).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            } catch {
                self.error = ErrorMessage.friendly(error)
            }
        }
    }

    private func appChanged() {
        path = ""
        entries = []
        preferences = []
        databases = []
        database = nil
        result = nil
        preview = nil
        error = nil
        Task { await load() }
    }

    public func reload() { Task { await load() } }

    /// Reads what the section shows. A read that is overtaken by a newer one is dropped.
    public func load() async {
        guard let device, let app else { return }
        generation += 1
        let mine = generation
        isLoading = true
        defer { if mine == generation { isLoading = false } }
        do {
            switch section {
            case .files:
                let read = try await service.list(path, of: app, on: device)
                guard mine == generation else { return }
                entries = read
            case .preferences:
                let read = try await service.preferences(of: app, on: device)
                guard mine == generation else { return }
                preferences = read
            case .database:
                let found = try await service.databases(of: app, on: device)
                guard mine == generation else { return }
                databases = found
                if database == nil || !found.contains(where: { $0.path == database }) { database = found.first?.path }
            }
            error = nil
        } catch {
            guard mine == generation else { return }
            self.error = ErrorMessage.friendly(error)
        }
    }

    // MARK: Files

    public func open(_ entry: AppDataEntry) {
        if entry.isDirectory {
            path = entry.path
            preview = nil
            Task { await load() }
        } else {
            Task { await read(entry) }
        }
    }

    public func goUp() {
        path = (path as NSString).deletingLastPathComponent
        preview = nil
        Task { await load() }
    }

    public func go(to folder: String) {
        path = folder
        preview = nil
        Task { await load() }
    }

    private func read(_ entry: AppDataEntry) async {
        guard let device, let app else { return }
        do {
            let data = try await service.read(entry.path, of: app, on: device, limit: 100_000)
            if let text = String(data: data, encoding: .utf8) {
                preview = (entry.path, text)
            } else {
                let hex = data.prefix(256).map { String(format: "%02x", $0) }.joined(separator: " ")
                preview = (entry.path, "Binary file, \(entry.size.map { "\($0) bytes" } ?? "size unknown"). First bytes:\n\(hex)")
            }
        } catch {
            self.error = ErrorMessage.friendly(error)
        }
    }

    public func closePreview() { preview = nil }

    // MARK: Preferences

    public func set(_ preference: AppPreference, to value: String) {
        guard let device, let app else { return }
        Task {
            do {
                try await service.setPreference(preference.key, to: value, kind: preference.kind, source: preference.source, of: app, on: device)
                await load()
            } catch {
                self.error = ErrorMessage.friendly(error)
            }
        }
    }

    public func delete(_ preference: AppPreference) {
        guard let device, let app else { return }
        Task {
            do {
                try await service.deletePreference(preference.key, source: preference.source, of: app, on: device)
                await load()
            } catch {
                self.error = ErrorMessage.friendly(error)
            }
        }
    }

    // MARK: Databases

    /// Whether the statements may change the database: only a simulator's, which is opened where it is.
    public var canWrite: Bool { device?.platform == .ios }

    public func runQuery(allowWrites: Bool = false) {
        guard let device, let app, let database else { return }
        let statement = sql.isEmpty ? "SELECT name, type FROM sqlite_master ORDER BY name" : sql
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                result = try await service.query(statement, database: database, of: app, on: device, allowWrites: allowWrites)
                error = nil
            } catch {
                result = nil
                self.error = ErrorMessage.friendly(error)
            }
        }
    }

    /// Fills the query for a table, and runs it.
    public func browse(table: String) {
        sql = "SELECT * FROM \"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
        runQuery()
    }
}
