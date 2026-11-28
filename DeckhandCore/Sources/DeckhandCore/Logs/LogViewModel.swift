import Foundation
import Observation

/// Streams the logs of the devices on the stage into one buffer, in the order the lines arrive, and keeps the last
/// `capacity` entries, filtered live. The filter and the apps picker belong to the focused device; the others add their lines.
@MainActor
@Observable
public final class LogViewModel {
    public enum State: Equatable, Sendable {
        case idle
        case streaming
        case failed(String)
    }

    public typealias AppCount = DeckhandCore.AppCount

    public private(set) var visible: [LogEntry] = []
    public private(set) var totalCount = 0
    /// Whether anything is streaming; when nothing is, the failure of a device that could not start.
    public var state: State {
        let states = streams.values.map(\.state)
        if states.contains(.streaming) { return .streaming }
        return states.first { if case .failed = $0 { true } else { false } } ?? .idle
    }
    /// Entries that arrived while paused and are not shown yet.
    public private(set) var queuedWhilePaused = 0
    public private(set) var apps: [AppCount] = []
    /// How many lines each device has, by device id, for the chips that show or hide a device.
    public private(set) var deviceCounts: [String: Int] = [:]
    /// Apps you installed on the current device, loaded when the app picker opens.
    public private(set) var yourApps: [String] = []
    public private(set) var isFindingApp = false
    public private(set) var discoveryMessage: String?
    /// The program to install when finding the app failed for lack of it.
    public private(set) var discoveryMissingTool: OptionalTool?

    /// Each device keeps its own filter, restored when you come back to it and across launches.
    public var filter = LogFilter() {
        didSet {
            guard filter != oldValue else { return }
            if let device { savedFilters[device.id] = filter; persistFilters() }
            scheduleRefilter()
        }
    }

    /// The devices whose lines show.
    public var shownDevices = DeviceSelection() {
        didSet { if shownDevices != oldValue { scheduleRefilter() } }
    }

    /// Whether anything hides lines: a search, a level, an app or a device.
    public var isFiltering: Bool { filter.isActive || !shownDevices.isAll }

    public var isPaused = false {
        didSet {
            guard isPaused != oldValue, !isPaused else { return }
            let queued = queue
            queue = []
            queuedWhilePaused = 0
            append(queued)
        }
    }

    /// How many lines are kept; lowering it drops the oldest lines at once.
    @ObservationIgnored public var capacity: Int {
        didSet {
            capacity = max(capacity, 100)
            guard capacity < oldValue, entries.count > capacity else { return }
            trimToCapacity()
        }
    }

    @ObservationIgnored private var entries: [LogEntry] = []
    @ObservationIgnored private var queue: [LogEntry] = []
    @ObservationIgnored private var appCounts: [String: Int] = [:]
    @ObservationIgnored private var perDeviceCounts: [String: Int] = [:]
    @ObservationIgnored private var matcher = LogFilter().compiled()
    @ObservationIgnored private var nextId = 1
    @ObservationIgnored private var refilterTask: Task<Void, Never>?
    /// The focused device: whose filter is shown and whose apps are listed.
    @ObservationIgnored private var device: Device?
    /// What is streaming, by device id. A stream that ended or failed stays here until its device stops or leaves the stage.
    private var streams: [String: DeviceStream] = [:]
    @ObservationIgnored private var nextToken = 0
    @ObservationIgnored private var savedFilters: [String: LogFilter] = [:]

    private let runner: any ShellRunner
    private let streamer: any ByteStreaming
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let debounce: Duration
    private let defaults: UserDefaults?
    private static let filtersKey = "logFilters"
    private static let maxSavedFilters = 100

    public init(runner: any ShellRunner = ProcessShellRunner(), streamer: any ByteStreaming = ProcessByteStreamer(),
                capacity: Int = 50_000, debounce: Duration = .milliseconds(150), defaults: UserDefaults? = nil,
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.filtersKey),
           let saved = try? JSONDecoder().decode([String: LogFilter].self, from: data) {
            savedFilters = saved
        }
        self.runner = runner
        self.streamer = streamer
        self.capacity = capacity
        self.debounce = debounce
        self.locateSDK = locateSDK
    }

    // MARK: Streaming

    /// One device's log: the task that reads it, and a token that lets lines of an older run be told from the current one.
    private struct DeviceStream {
        var token: Int
        var task: Task<Void, Never>?
        var state: State
    }

    /// Makes the streams match the stage: a running device that is not streaming starts, a stopped one stops (its lines
    /// stay), and a device that is not on the stage any more is dropped with its lines. Streams that run are left alone,
    /// so adding a device does not replay the others'. `focus` is the device the filter and the apps picker are about, and it
    /// always shows.
    public func sync(devices: [Device], focus: Device?) {
        let onStage = Set(devices.map(\.id))
        for id in streams.keys where !onStage.contains(id) { drop(id) }
        for device in devices where device.state != .running { closeStream(of: device.id) }
        setFocus(focus)
        // the filter and the apps picker are the focused device's: its lines must not be the ones that are hidden
        if let focus { shownDevices.reveal(focus.id, among: devices.map(\.id)) }
        for device in devices where device.state == .running && streams[device.id] == nil { open(device) }
    }

    /// The log of one device only, from a clean buffer: what `sync` is for a stage of one that starts over.
    public func start(_ device: Device) {
        stop()
        clear()
        sync(devices: [device], focus: device)
    }

    public func stop() {
        for stream in streams.values { stream.task?.cancel() }
        streams = [:]
        refilterTask?.cancel()
    }

    public func clear() {
        entries = []
        queue = []
        queuedWhilePaused = 0
        appCounts = [:]
        perDeviceCounts = [:]
        visible = []
        totalCount = 0
        apps = []
        deviceCounts = [:]
    }

    /// Forgets the lines of one device.
    public func clear(device id: String) {
        entries.removeAll { $0.deviceId == id }
        queue.removeAll { $0.deviceId == id }
        queuedWhilePaused = queue.count
        rebuildCounts()
        refilterNow()
        totalCount = entries.count
        publishCounts()
    }

    public func state(of device: Device) -> State { streams[device.id]?.state ?? .idle }

    private func setFocus(_ focus: Device?) {
        guard let focus, device?.id != focus.id else { return }
        device = nil   // switching device must not write the old filter over the new device's
        filter = savedFilters[focus.id] ?? LogFilter()
        device = focus
        yourApps = []
        discoveryMessage = nil
    }

    private func open(_ device: Device) {
        // a device that runs again has a new log, and logcat starts with the last lines of the old one
        if perDeviceCounts[device.id] != nil { clear(device: device.id) }
        let source: LogSource
        do {
            source = try LogSource.make(for: device, sdk: locateSDK())
        } catch {
            streams[device.id] = DeviceStream(token: 0, task: nil, state: .failed(String(describing: error)))
            return
        }
        nextToken += 1
        let token = nextToken
        let id = device.id
        let runner = runner
        let streamer = streamer
        let task = Task.detached { [weak self] in
            var splitter = LineSplitter()
            let names = source.adbPath.flatMap { adb in
                source.serial.map { AndroidProcessNames(runner: runner, adbPath: adb, serial: $0) }
            }
            do {
                for try await chunk in streamer.stream(source.executable, source.arguments) {
                    var batch: [LogEntry] = []
                    for line in splitter.push(chunk) {
                        guard var entry = source.parse(line) else { continue }
                        entry.deviceId = id
                        if entry.app == nil, let pid = entry.pid, let names { entry.app = await names.name(for: pid) }
                        batch.append(entry)
                    }
                    if !batch.isEmpty { await self?.receive(batch, from: id, token: token) }
                }
                await self?.finish(id, token: token, error: nil)
            } catch {
                await self?.finish(id, token: token, error: ErrorMessage.friendly(error))
            }
        }
        streams[id] = DeviceStream(token: token, task: task, state: .streaming)
    }

    /// Ends the reading of a device's log. Its lines stay, and it can be started again.
    private func closeStream(of id: String) {
        streams[id]?.task?.cancel()
        streams[id] = nil
    }

    /// A device that left the stage: its stream ends and so do its lines.
    private func drop(_ id: String) {
        closeStream(of: id)
        shownDevices.forget(id)
        clear(device: id)
    }

    private func receive(_ batch: [LogEntry], from id: String, token: Int) {
        guard streams[id]?.token == token else { return }
        ingest(batch)
    }

    private func finish(_ id: String, token: Int, error: String?) {
        guard streams[id]?.token == token else { return }
        streams[id]?.task = nil
        streams[id]?.state = error.map(State.failed) ?? .idle
    }

    // MARK: Apps

    /// Loads the apps you installed on the current device. Only runs when the picker opens.
    public func loadYourApps() async {
        guard let device else { return }
        let discovery = LogAppDiscovery(runner: runner, sdk: locateSDK())
        yourApps = (try? await discovery.yourApps(on: device)) ?? []
    }

    /// Filters the log to the app in the foreground on the device.
    public func filterToCurrentApp() async {
        guard let device, !isFindingApp else { return }
        isFindingApp = true
        discoveryMessage = nil
        discoveryMissingTool = nil
        defer { isFindingApp = false }
        do {
            let app = try await LogAppDiscovery(runner: runner, sdk: locateSDK()).currentApp(on: device)
            filter.apps = [app]
        } catch {
            discoveryMessage = (error as? MissingToolError)?.errorDescription ?? String(describing: error)
            discoveryMissingTool = (error as? MissingToolError)?.tool
        }
    }

    private func persistFilters() {
        guard let defaults else { return }
        if savedFilters.count > Self.maxSavedFilters {
            savedFilters = Dictionary(uniqueKeysWithValues: savedFilters.sorted { $0.key < $1.key }.suffix(Self.maxSavedFilters / 2).map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(savedFilters) { defaults.set(data, forKey: Self.filtersKey) }
    }

    // MARK: Entries

    func ingest(_ batch: [LogEntry]) {
        if isPaused {
            queue.append(contentsOf: batch)
            queuedWhilePaused = queue.count
            return
        }
        append(batch)
    }

    private func append(_ batch: [LogEntry]) {
        guard !batch.isEmpty else { return }
        var numbered: [LogEntry] = []
        numbered.reserveCapacity(batch.count)
        for var entry in batch {
            entry.id = nextId
            nextId += 1
            appCounts[entry.appName, default: 0] += 1
            perDeviceCounts[entry.deviceId, default: 0] += 1
            numbered.append(entry)
        }
        entries.append(contentsOf: numbered)
        if entries.count > capacity {
            trimToCapacity()
        } else {
            visible.append(contentsOf: numbered.filter(shows))
        }
        totalCount = entries.count
        publishCounts()
    }

    /// Drops the oldest lines, plus a tenth more so trimming does not happen on every batch.
    private func trimToCapacity() {
        entries.removeFirst(min(entries.count, max(entries.count - capacity, capacity / 10)))
        rebuildCounts()
        refilterNow()
        totalCount = entries.count
        publishCounts()
    }

    private func rebuildCounts() {
        appCounts = entries.reduce(into: [:]) { $0[$1.appName, default: 0] += 1 }
        perDeviceCounts = entries.reduce(into: [:]) { $0[$1.deviceId, default: 0] += 1 }
    }

    private func publishCounts() {
        apps = appCounts.map { AppCount(name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
        deviceCounts = perDeviceCounts
    }

    private func scheduleRefilter() {
        refilterTask?.cancel()
        refilterTask = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            refilterNow()
        }
    }

    private func refilterNow() {
        matcher = filter.compiled()
        visible = isFiltering ? entries.filter(shows) : entries
    }

    /// Whether the filter and the choice of devices let a line through.
    private func shows(_ entry: LogEntry) -> Bool {
        shownDevices.shows(entry.deviceId) && matcher.matches(entry)
    }

    /// Whole lines, one per row, for copying or saving.
    public func text(of entries: [LogEntry]? = nil) -> String {
        (entries ?? visible).map(\.line).joined(separator: "\n")
    }

    /// Only the messages, one per row.
    public func messages(of entries: [LogEntry]? = nil) -> String {
        (entries ?? visible).map(\.message).joined(separator: "\n")
    }
}
