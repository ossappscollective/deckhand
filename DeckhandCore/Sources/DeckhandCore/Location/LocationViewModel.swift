import Foundation
import Observation

/// The Location tool: one place or a whole route that is sent to the simulators and emulators it is pointed at, with the
/// map's part of the state (what is chosen, what is found, where the device is) and what is kept for the next launch.
@MainActor
@Observable
public final class LocationViewModel {
    public enum RoutingState: Equatable, Sendable {
        case idle
        case loading
        case failed(String)
    }

    public enum PlaybackState: Equatable, Sendable {
        case idle
        case playing
        case paused
        /// A route that is played once reached its end.
        case finished

        public var isActive: Bool { self == .playing || self == .paused }
    }

    // MARK: What is chosen

    public var mode: LocationMode { didSet { if mode != oldValue { changed() } } }
    /// The last place that was set.
    public private(set) var pin: GeoPoint?
    /// The places a drawn route goes through, in order. A route from a file shows its two ends here, which cannot be moved.
    public private(set) var waypoints: [GeoPoint] = []
    public private(set) var path: RoutePath? {
        didSet { pathRevision += 1 }
    }
    /// Raised each time the path changes, so a map need not compare thousands of points to know.
    public private(set) var pathRevision = 0
    public private(set) var routeName: String?
    public private(set) var origin: RouteOrigin = .drawn
    public var profile: RoutingProfile {
        didSet {
            guard profile != oldValue else { return }
            changed()
            if origin == .drawn { reroute() }
        }
    }

    // MARK: How it is played

    public var pace: PaceChoice { didSet { if pace != oldValue { paceChanged() } } }
    /// Kilometres per hour, for a fixed pace.
    public var fixedSpeed: Double { didSet { if fixedSpeed != oldValue { paceChanged() } } }
    public var speedFactor: Double {
        didSet {
            guard speedFactor != oldValue else { return }
            player?.factor = speedFactor
            changed()
        }
    }
    public var repeatMode: RoutePlayer.Repeat {
        didSet {
            player?.repeatMode = repeatMode
            if repeatMode != oldValue { changed() }
        }
    }
    /// Metres of GPS wobble; 0 for a perfect fix.
    public var noise: Double {
        didSet {
            guard noise != oldValue else { return }
            gps.meters = noise
            changed()
        }
    }
    /// Seconds between two positions sent to the devices.
    public var interval: Double { didSet { if interval != oldValue { changed() } } }
    /// Metres above sea level for a place or a route that has no heights of its own.
    public var altitude: Double { didSet { if altitude != oldValue { changed() } } }

    // MARK: Map

    public var mapStyle: String { didSet { if mapStyle != oldValue { changed() } } }
    public private(set) var mapCenter: GeoPoint?
    public private(set) var mapZoom: Double?
    /// Whether the map keeps the moving device in view.
    public var followsDevice = true
    /// A place the map was asked to go to.
    public struct MapFocus: Equatable, Sendable {
        public var point: GeoPoint
        public var zoom: Double?
        public var revision: Int
    }
    public private(set) var focus: MapFocus?
    /// Raised when the map should show the whole route, and when it must be told again what is on it.
    public private(set) var fitRevision = 0
    public private(set) var refreshRevision = 0

    // MARK: What is going on

    public private(set) var routing = RoutingState.idle
    public private(set) var playback = PlaybackState.idle
    /// Where the route is, as it plays.
    public private(set) var current: PlaybackSample?
    /// The last position the devices were given.
    public private(set) var lastSent: LocationSample?
    public private(set) var history: [RouteHistoryEntry] = []
    public private(set) var message: DeviceToolsViewModel.Message?
    public private(set) var targets: [Device] = []

    /// Whether the pace the route carries (a file's times or speeds, the router's estimate) can be used.
    public var hasRecordedPace: Bool { path?.hasRecordedPace ?? false }

    /// The metres per second that a fixed pace is.
    public var fixedMetresPerSecond: Double { Geo.metresPerSecond(fromKilometresPerHour: fixedSpeed) }

    /// Seconds the route takes at the chosen pace, at a speed factor of 1.
    public var routeDuration: Double? { player?.duration }

    public var isPlayable: Bool { path?.isPlayable ?? false }

    // MARK: Internals

    @ObservationIgnored private let store: LocationStore
    @ObservationIgnored private let runner: any ShellRunner
    @ObservationIgnored private let locateSDK: @Sendable () -> AndroidSDK?
    @ObservationIgnored private let routingServer: @Sendable () -> URL
    @ObservationIgnored private let fetch: HTTPFetch
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var player: RoutePlayer?
    @ObservationIgnored private var gps: GPSNoise
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var routingTask: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var restoring = true

    public init(store: LocationStore = LocationStore(), runner: any ShellRunner = ProcessShellRunner(),
                routingServer: @escaping @Sendable () -> URL = { Routing.publicServer },
                fetch: @escaping HTTPFetch = HTTP.live, debounce: Duration = .milliseconds(400),
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.store = store
        self.runner = runner
        self.routingServer = routingServer
        self.fetch = fetch
        self.debounce = debounce
        self.locateSDK = locateSDK
        let session = store.loadSession()
        mode = session.mode
        pin = session.pin
        profile = session.profile
        pace = session.pace
        fixedSpeed = session.fixedSpeed
        speedFactor = session.speedFactor
        repeatMode = session.repeatMode
        noise = session.noise
        interval = session.interval
        altitude = session.altitude
        mapStyle = session.mapStyle
        mapCenter = session.mapCenter
        mapZoom = session.mapZoom
        gps = GPSNoise(meters: session.noise)
        history = store.history()
        restore(session)
        restoring = false
    }

    private func restore(_ session: LocationSession) {
        origin = session.origin
        routeName = session.routeName
        switch session.origin {
        case .drawn:
            waypoints = session.waypoints
            if let points = session.path, points.count > 1 { setPath(RoutePath(points: points, times: session.times)) }
        case .file(let id):
            guard let entry = history.first(where: { $0.id == id }), let data = store.gpx(of: entry),
                  let track = try? GPX.parse(data).primary else {
                origin = .drawn
                routeName = nil
                return
            }
            let loaded = track.path
            waypoints = [loaded.points.first, loaded.points.last].compactMap { $0 }
            setPath(loaded)
        }
    }

    // MARK: Devices

    /// The devices a position is sent to: the ones the tools act on. A route that plays goes on with the new ones.
    public func setTargets(_ devices: [Device]) {
        targets = devices
    }

    private var usableTargets: [Device] {
        targets.filter { $0.state == .running && DeviceTool.location(latitude: 0, longitude: 0).isSupported(for: $0) }
    }

    public func dismissMessage() { message = nil }

    private func say(_ text: String, isError: Bool = false) {
        message = DeviceToolsViewModel.Message(text: text, isError: isError)
    }

    // MARK: A place

    /// Moves the devices to a place and keeps it as the last one.
    public func setPoint(_ point: GeoPoint) async {
        guard point.isValid else {
            say("That is not a place on Earth", isError: true)
            return
        }
        stop()
        pin = point
        changed()
        var place = point
        if place.elevation == nil { place.elevation = altitude != 0 ? altitude : nil }
        await send(LocationSample(point: place), describing: "Location set")
    }

    /// Puts the last place on the devices again (a device that started after it was chosen has none).
    public func sendPin() async {
        guard let pin else { return }
        await setPoint(pin)
    }

    /// Stops simulating: iOS simulators go back to having no location, an Android emulator keeps its last fix (it has no way
    /// to forget it).
    public func clear() async {
        stop()
        let devices = usableTargets
        let ios = devices.filter { $0.platform == .ios }
        for device in ios {
            do {
                try await SimulatorTools(runner: runner).clearLocation(device)
            } catch {
                say(ErrorMessage.friendly(error), isError: true)
                return
            }
        }
        if let sdk = locateSDK() {
            for device in devices where device.platform == .android {
                await EmulatorTools(runner: runner, sdk: sdk).releaseLocation(device)
            }
        }
        lastSent = nil
        say(ios.isEmpty ? "Android keeps its last position: set another one" : "Location cleared")
    }

    // MARK: A route

    /// Draws a route through places given at once (an assistant's), and waits until the router has found the way.
    public func drawRoute(through places: [GeoPoint], profile newProfile: RoutingProfile) async {
        stop()
        routingTask?.cancel()
        origin = .drawn
        routeName = nil
        waypoints = places
        mode = .route
        profile = newProfile
        reroute()
        await waitForRouting()
        fitRevision += 1
    }

    /// Adds a stop to the route. Nothing is done for a route that comes from a file.
    public func addWaypoint(_ point: GeoPoint) {
        guard editable() else { return }
        stop()
        waypoints.append(point)
        reroute()
    }

    public func insertWaypoint(_ point: GeoPoint, at index: Int) {
        guard editable() else { return }
        stop()
        waypoints.insert(point, at: min(max(index, 0), waypoints.count))
        reroute()
    }

    public func moveWaypoint(_ index: Int, to point: GeoPoint) {
        guard waypoints.indices.contains(index), editable() else { return }
        stop()
        waypoints[index] = point
        reroute()
    }

    public func removeWaypoint(_ index: Int) {
        guard waypoints.indices.contains(index), editable() else { return }
        stop()
        waypoints.remove(at: index)
        reroute()
    }

    /// Whether the route can be edited; when it cannot, the map is told to put back what it moved.
    private func editable() -> Bool {
        if origin == .drawn { return true }
        say("This route comes from a GPX file. Clear it to draw another one.")
        refreshRevision += 1
        return false
    }

    public func clearRoute() {
        stop()
        routingTask?.cancel()
        // a file's pace is of that file: the next route starts at the fixed speed that is shown
        if case .file = origin { pace = .fixed }
        origin = .drawn
        routeName = nil
        waypoints = []
        path = nil
        player = nil
        current = nil
        routing = .idle
        changed()
    }

    /// The same route, the other way: a drawn one is found again from its last stop (a street may go one way only), a file's is
    /// played backwards.
    public func reverseRoute() {
        guard let route = path else { return }
        stop()
        waypoints.reverse()
        if origin == .drawn {
            reroute()
            return
        }
        let times = route.recordedTimes.map { times in times.reversed().map { (times.last ?? 0) - $0 } }
        setPath(RoutePath(points: route.points.reversed(), times: times))
        fitRevision += 1
        changed()
    }

    /// Finds the way through the places again.
    public func reroute() {
        routingTask?.cancel()
        guard origin == .drawn else { return }
        guard waypoints.count > 1 else {
            path = nil
            player = nil
            current = nil
            routing = .idle
            changed()
            return
        }
        routing = .loading
        changed()
        let places = waypoints, chosen = profile
        let router = Routing(baseURL: routingServer(), fetch: fetch)
        let wait = debounce
        routingTask = Task { [weak self] in
            // the places change as the map is clicked: only the last set is looked up
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            do {
                let trip = try await router.route(through: places, profile: chosen)
                guard !Task.isCancelled else { return }
                self?.routed(trip, for: places)
            } catch {
                guard !Task.isCancelled else { return }
                self?.routingFailed(error)
            }
        }
    }

    private func routed(_ trip: RoutedTrip, for places: [GeoPoint]) {
        guard origin == .drawn, places == waypoints else { return }
        routing = .idle
        setPath(trip.path)
        changed()
    }

    private func routingFailed(_ error: Error) {
        routing = .failed(error is RoutingError ? error.localizedDescription : "No route: \(error.localizedDescription)")
        path = nil
        player = nil
        current = nil
        changed()
    }

    /// Waits for the router, for a caller that has to do something with what it finds.
    public func waitForRouting() async {
        await routingTask?.value
    }

    private func setPath(_ newPath: RoutePath) {
        path = newPath
        if pace == .recorded, !newPath.hasRecordedPace { pace = .fixed }
        makePlayer()
    }

    private func makePlayer() {
        guard let path, path.isPlayable else {
            player = nil
            current = nil
            return
        }
        var made = RoutePlayer(path: path, pace: currentPace)
        made.factor = speedFactor
        made.repeatMode = repeatMode
        player = made
        current = nil
    }

    private var currentPace: RoutePace {
        pace == .recorded && hasRecordedPace ? .recorded : .fixed(fixedMetresPerSecond)
    }

    private func paceChanged() {
        player?.setPace(currentPace)
        if let player, playback.isActive { current = player.sample() }
        changed()
    }

    // MARK: Playing

    /// Starts the route from where it is (from the start when it is over, or was never started).
    public func play() async {
        guard var route = player else {
            say("Choose at least two places, or import a GPX file", isError: true)
            return
        }
        guard !usableTargets.isEmpty else {
            say(targets.isEmpty ? "No device to move" : "Start a simulator or an emulator first", isError: true)
            return
        }
        if playback == .finished || route.isFinished {
            route.restart()
            player = route
        }
        playback = .playing
        failures = 0
        message = nil
        await emit(from: route.sample())
        startTicking()
    }

    public func pause() {
        guard playback == .playing else { return }
        ticker?.cancel()
        playback = .paused
    }

    public func resume() async {
        guard playback == .paused else { return }
        await play()
    }

    /// Stops and goes back to the start of the route; the devices stay where they were.
    public func stop() {
        ticker?.cancel()
        ticker = nil
        guard playback != .idle || current != nil else { return }
        playback = .idle
        player?.restart()
        current = nil
    }

    /// Goes to a share of the route; the devices follow at once.
    public func seek(to fraction: Double) async {
        guard var route = player else { return }
        route.seek(fraction: fraction)
        player = route
        if playback == .finished { playback = .paused }
        if playback == .idle { playback = .paused }
        let sample = route.sample()
        current = sample
        await emit(from: sample, report: false)
    }

    private func startTicking() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                guard let wait = self?.interval else { return }
                try? await clock.sleep(for: .seconds(max(wait, 0.1)))
                guard !Task.isCancelled, let self else { return }
                let now = clock.now
                let seconds = (now - last).seconds
                last = now
                // after a sleep or a long pause of the Mac the route does not jump ahead by all that time
                await tick(elapsed: min(seconds, max(self.interval * 3, 3)))
            }
        }
    }

    /// One step of the playing route: the clock of the real thing goes through here, and a test calls it with the time it likes.
    func tick(elapsed: Double) async {
        guard playback == .playing, var route = player else { return }
        route.advance(by: elapsed)
        player = route
        await emit(from: route.sample())
        if route.isFinished, playback == .playing {
            playback = .finished
            ticker?.cancel()
            say("The route is over")
        }
    }

    private func emit(from sample: PlaybackSample, report: Bool = true) async {
        current = sample
        var point = sample.point
        if point.elevation == nil, altitude != 0 { point.elevation = altitude }
        let moving = playback == .playing
        let output = gps.apply(to: LocationSample(point: point, speed: moving ? sample.speed : 0, bearing: sample.bearing))
        let delivered = await send(output, describing: nil)
        guard report else { return }
        if delivered { failures = 0 } else {
            failures += 1
            if failures >= 3, playback == .playing {
                pause()
                say("Paused: the devices did not take the position", isError: true)
            }
        }
    }

    // MARK: Delivery

    @discardableResult
    private func send(_ sample: LocationSample, describing success: String?) async -> Bool {
        let devices = usableTargets
        guard !devices.isEmpty else {
            if success != nil { say(targets.isEmpty ? "No device to move" : "Start a simulator or an emulator first", isError: true) }
            return false
        }
        let runner = runner, sdk = locateSDK()
        let results = await withTaskGroup(of: (String, String?).self) { group in
            for device in devices {
                group.addTask {
                    do {
                        try await Self.deliver(sample, to: device, runner: runner, sdk: sdk)
                        return (device.name, nil)
                    } catch {
                        return (device.name, ErrorMessage.friendly(error))
                    }
                }
            }
            var all: [(String, String?)] = []
            for await result in group { all.append(result) }
            return all
        }
        lastSent = sample
        if let failure = results.first(where: { $0.1 != nil }) {
            say(results.count > 1 ? "\(failure.0): \(failure.1 ?? "")" : failure.1 ?? "", isError: true)
            return false
        }
        if let success { say(success) }
        return true
    }

    nonisolated static func deliver(_ sample: LocationSample, to device: Device, runner: any ShellRunner, sdk: AndroidSDK?) async throws {
        switch device.platform {
        case .ios:
            try await SimulatorTools(runner: runner).setLocation(device, sample: sample)
        case .android:
            guard let sdk else { throw ShellError(command: "android", exitCode: 1, stderr: "Android SDK not found — set path in Settings") }
            try await EmulatorTools(runner: runner, sdk: sdk).setLocation(device, sample: sample)
        }
    }

    // MARK: Files

    /// Reads a GPX file, keeps a copy in the history and shows its route.
    public func importGPX(at url: URL) async {
        do {
            let data = try Data(contentsOf: url)
            let document = try GPX.parse(data)
            let name = document.name ?? url.deletingPathExtension().lastPathComponent
            guard document.primary != nil else {
                // only places: they are the stops of a route for the router to find
                guard document.waypoints.count > 1 else { throw GPXError.empty }
                stop()
                origin = .drawn
                routeName = name
                waypoints = document.waypoints.map(\.point)
                mode = .route
                reroute()
                fitRevision += 1
                say("\(document.waypoints.count) waypoints of \(name)")
                return
            }
            let entry = try store.add(gpx: data, name: name, kind: .imported)
            history = store.history()
            open(entry, data: data)
            if document.tracks.count + document.routes.count > 1 {
                say("\(name): the longest of \(document.tracks.count + document.routes.count) tracks")
            }
        } catch {
            say(error.localizedDescription, isError: true)
        }
    }

    /// Shows a route of the history.
    public func open(_ entry: RouteHistoryEntry) {
        guard let data = store.gpx(of: entry) else {
            say("The file of \(entry.name) is gone", isError: true)
            history = store.history()
            return
        }
        open(entry, data: data)
    }

    private func open(_ entry: RouteHistoryEntry, data: Data) {
        guard let track = try? GPX.parse(data).primary else {
            say("\(entry.name) has no track", isError: true)
            return
        }
        stop()
        routingTask?.cancel()
        routing = .idle
        let loaded = track.path
        origin = .file(id: entry.id)
        routeName = entry.name
        waypoints = [loaded.points.first, loaded.points.last].compactMap { $0 }
        mode = .route
        pace = loaded.hasRecordedPace ? .recorded : .fixed
        setPath(loaded)
        fitRevision += 1
        changed()
        say("\(entry.name) · \(Self.distanceText(loaded.length))")
    }

    public func removeFromHistory(_ entry: RouteHistoryEntry) {
        store.remove(entry)
        history = store.history()
        if origin == .file(id: entry.id) { origin = .drawn }
    }

    public func clearHistory() {
        store.clearHistory()
        history = []
    }

    public func rename(_ entry: RouteHistoryEntry, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.rename(entry, to: trimmed)
        history = store.history()
        if origin == .file(id: entry.id) { routeName = trimmed }
    }

    /// Keeps the route on the map in the history, so it can come back as a file.
    @discardableResult
    public func saveRoute(named name: String) -> RouteHistoryEntry? {
        guard let route = path, route.points.count > 1 else { return nil }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = GPX.write(name: title.isEmpty ? "Route" : title, path: route, waypoints: origin == .drawn ? waypoints : [], start: Date())
        guard let entry = try? store.add(gpx: data, name: title.isEmpty ? "Route" : title, kind: .saved) else { return nil }
        history = store.history()
        origin = .file(id: entry.id)
        routeName = entry.name
        changed()
        say("Saved \(entry.name)")
        return entry
    }

    /// The route as a GPX file, for a file the person chooses.
    public func gpxData(name: String?) -> Data? {
        guard let route = path else { return nil }
        return GPX.write(name: name ?? routeName ?? "Route", path: route, waypoints: origin == .drawn ? waypoints : [], start: Date())
    }

    // MARK: Map

    public func mapMoved(center: GeoPoint, zoom: Double) {
        mapCenter = center
        mapZoom = zoom
        changed()
    }

    public func requestFit() { fitRevision += 1 }

    /// Takes the map to a place (a search result, a pasted position) without choosing it.
    public func show(_ point: GeoPoint, zoom: Double? = 15) {
        focus = MapFocus(point: point, zoom: zoom, revision: (focus?.revision ?? 0) + 1)
    }

    // MARK: Keeping

    private func changed() {
        guard !restoring else { return }
        saving?.cancel()
        let snapshot = session
        let store = store
        saving = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            store.save(snapshot)
        }
    }

    /// Writes the session now, for a test and for quitting.
    public func saveNow() {
        saving?.cancel()
        store.save(session)
    }

    var session: LocationSession {
        var value = LocationSession()
        value.mode = mode
        value.pin = pin
        value.waypoints = origin == .drawn ? waypoints : []
        value.profile = profile
        value.origin = origin
        value.routeName = routeName
        if origin == .drawn, let path {
            value.path = path.points
            value.times = path.recordedTimes
        }
        value.pace = pace
        value.fixedSpeed = fixedSpeed
        value.speedFactor = speedFactor
        value.repeatMode = repeatMode
        value.noise = noise
        value.interval = interval
        value.altitude = altitude
        value.mapStyle = mapStyle
        value.mapCenter = mapCenter
        value.mapZoom = mapZoom
        return value
    }

    // MARK: Text

    public static func distanceText(_ metres: Double) -> String {
        metres >= 1000 ? String(format: "%.1f km", metres / 1000) : String(format: "%.0f m", metres)
    }

    public static func durationText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        if hours > 0 { return String(format: "%d h %02d min", hours, minutes) }
        if minutes > 0 { return String(format: "%d min %02d s", minutes, rest) }
        return "\(rest) s"
    }
}

// MARK: For assistants

extension LocationViewModel {
    /// Changes how the route plays, for what is given.
    public func apply(speedKmh: Double?, factor: Double, repeatMode newRepeat: RoutePlayer.Repeat?) {
        if let speedKmh {
            fixedSpeed = speedKmh
            pace = .fixed
        } else if hasRecordedPace {
            pace = .recorded
        }
        speedFactor = factor
        if let newRepeat { repeatMode = newRepeat }
    }

    /// `12.3 km, 18 min`, for a message.
    public var routeSummary: String {
        guard let path else { return "no route" }
        var text = Self.distanceText(path.length)
        if let duration = routeDuration { text += ", " + Self.durationText(duration / speedFactor) }
        if let name = routeName { text = "“\(name)”: " + text }
        return "route " + text
    }

    /// Where the route is, in words.
    public var statusText: String {
        guard path != nil else { return "No route. play_route starts one." }
        var lines = ["Route: \(routeSummary.dropFirst(6))", "State: \(playback)"]
        if let current {
            lines.append("Progress: \(Int((current.fraction * 100).rounded()))%")
            lines.append("Position: \(current.point.text)")
            lines.append(String(format: "Speed: %.0f km/h, heading %.0f°", Geo.kilometresPerHour(fromMetresPerSecond: current.speed), current.bearing))
        }
        lines.append(String(format: "Speed factor: %g×", speedFactor))
        return lines.joined(separator: "\n")
    }
}
