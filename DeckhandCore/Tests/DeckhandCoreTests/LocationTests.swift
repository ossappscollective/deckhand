import Foundation
import Testing
@testable import DeckhandCore

private let paris = GeoPoint(latitude: 48.8584, longitude: 2.2945)
private let london = GeoPoint(latitude: 51.5007, longitude: -0.1246)

/// A straight line of `metres` going east from the origin.
private func line(metres: Double, pieces: Int = 10) -> [GeoPoint] {
    let start = GeoPoint(latitude: 0, longitude: 0)
    return (0...pieces).map { Geo.destination(from: start, bearing: 90, distance: metres * Double($0) / Double(pieces)) }
}

// MARK: Maths and text

@Test func distanceAndBearingBetweenParisAndLondon() {
    let distance = Geo.distance(from: paris, to: london)
    #expect(abs(distance - 340_000) < 5_000)
    #expect(abs(Geo.bearing(from: paris, to: london) - 330) < 3)
    #expect(Geo.distance(from: paris, to: paris) == 0)
}

@Test func destinationGoesBackToTheOrigin() {
    let there = Geo.destination(from: paris, bearing: 123, distance: 4_567)
    #expect(abs(Geo.distance(from: paris, to: there) - 4_567) < 0.5)
    #expect(abs(Geo.bearing(from: paris, to: there) - 123) < 0.1)
}

@Test func interpolationTakesTheShortWayRoundTheAntimeridian() {
    let a = GeoPoint(latitude: 0, longitude: 179)
    let b = GeoPoint(latitude: 0, longitude: -179)
    let middle = Geo.interpolate(from: a, to: b, fraction: 0.5)
    #expect(abs(abs(middle.longitude) - 180) < 1e-9)
    #expect(Geo.interpolate(from: GeoPoint(latitude: 0, longitude: 0, elevation: 10), to: GeoPoint(latitude: 2, longitude: 2, elevation: 30), fraction: 0.5).elevation == 20)
}

@Test func coordinatesForACommandLineHaveNoExponent() {
    #expect(Geo.format(0.00001) == "0.00001")
    #expect(Geo.format(48.85) == "48.85")
    #expect(Geo.format(-0.0) == "0")
    #expect(Geo.format(2.0) == "2")
    #expect(Geo.format(35.04, digits: 1) == "35")
}

@Test func placesAreReadFromTheWayPeoplePasteThem() throws {
    #expect(GeoPoint.parse("48.8584, 2.2945") == paris)
    #expect(GeoPoint.parse("48.8584 2.2945") == paris)
    #expect(GeoPoint.parse(" 48.8584,2.2945 ") == paris)
    #expect(GeoPoint.parse("48,8584 2,2945") == paris)
    #expect(GeoPoint.parse("geo:48.8584,2.2945?z=15") == paris)
    #expect(GeoPoint.parse("https://www.google.com/maps/@48.8584,2.2945,15z") == paris)
    #expect(GeoPoint.parse("https://maps.apple.com/?ll=48.8584,2.2945") == paris)
    let hemispheres = try #require(GeoPoint.parse("33.8688° S, 151.2093° E"))
    #expect(hemispheres.latitude == -33.8688 && hemispheres.longitude == 151.2093)
    #expect(GeoPoint.parse("-33.8688, -70.6693") == GeoPoint(latitude: -33.8688, longitude: -70.6693))
    #expect(GeoPoint.parse("") == nil)
    #expect(GeoPoint.parse("Eiffel Tower") == nil)
    #expect(GeoPoint.parse("91, 2") == nil)
    #expect(GeoPoint.parse("1, 2, 3") == nil)
}

@Test func polylineDecodesAndEncodes() {
    // the example of Google's documentation, five decimals
    let points = Polyline.decode("_p~iF~ps|U_ulLnnqC_mqNvxq`@", precision: 5)
    #expect(points.count == 3)
    #expect(abs(points[0].latitude - 38.5) < 1e-9 && abs(points[0].longitude + 120.2) < 1e-9)
    #expect(abs(points[2].latitude - 43.252) < 1e-9 && abs(points[2].longitude + 126.453) < 1e-9)
    let there = [paris, london, GeoPoint(latitude: -33.868812, longitude: 151.209284)]
    let back = Polyline.decode(Polyline.encode(there))
    #expect(back.count == 3)
    for (a, b) in zip(there, back) { #expect(abs(a.latitude - b.latitude) < 1e-6 && abs(a.longitude - b.longitude) < 1e-6) }
    #expect(Polyline.decode("").isEmpty)
}

// MARK: GPX

private let sampleGPX = """
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1"
     xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">
  <metadata><name>Morning ride</name></metadata>
  <wpt lat="48.0" lon="2.0"><name>Cafe</name></wpt>
  <trk><name>Ride</name><trkseg>
    <trkpt lat="48.0000" lon="2.0000"><ele>35.5</ele><time>2026-01-01T08:00:00Z</time>
      <extensions><gpxtpx:TrackPointExtension><gpxtpx:speed>5.5</gpxtpx:speed></gpxtpx:TrackPointExtension></extensions></trkpt>
    <trkpt lat="48.0010" lon="2.0000"><ele>36</ele><time>2026-01-01T08:00:20.500Z</time></trkpt>
    <trkpt lat="48.0020" lon="2.0000"><time>2026-01-01T08:00:40Z</time></trkpt>
  </trkseg></trk>
</gpx>
"""

@Test func gpxIsReadWithTimesHeightsAndSpeeds() throws {
    let document = try GPX.parse(Data(sampleGPX.utf8))
    #expect(document.name == "Morning ride")
    #expect(document.waypoints == [GPXWaypoint(name: "Cafe", point: GeoPoint(latitude: 48, longitude: 2))])
    let track = try #require(document.primary)
    #expect(track.name == "Ride")
    #expect(track.points.count == 3)
    #expect(track.points[0].point.elevation == 35.5)
    #expect(track.points[0].speed == 5.5)
    #expect(track.points[1].speed == nil)
    #expect(track.duration == 40)
    let path = track.path
    #expect(path.recordedTimes == [0, 20.5, 40])
    #expect(abs(path.length - 222) < 3)
}

@Test func gpxWithoutTimesUsesItsSpeeds() throws {
    let xml = """
    <gpx version="1.0"><trk><trkseg>
      <trkpt lat="0" lon="0"><speed>10</speed></trkpt>
      <trkpt lat="0" lon="0.001"><speed>10</speed></trkpt>
    </trkseg></trk></gpx>
    """
    let path = try #require(GPX.parse(Data(xml.utf8)).primary).path
    let times = try #require(path.recordedTimes)
    #expect(abs(times[1] - path.length / 10) < 1e-9)
}

@Test func gpxWithNothingToPaceHasNoRecordedPace() throws {
    let xml = #"<gpx><rte><name>R</name><rtept lat="1" lon="1"/><rtept lat="1" lon="1.01"/></rte></gpx>"#
    let track = try #require(GPX.parse(Data(xml.utf8)).primary)
    #expect(track.name == "R")
    #expect(track.path.recordedTimes == nil)
    #expect(!track.path.hasRecordedPace)
}

@Test func gpxErrors() {
    #expect(throws: GPXError.notGPX) { try GPX.parse(Data("hello".utf8)) }
    #expect(throws: GPXError.notGPX) { try GPX.parse(Data("<html></html>".utf8)) }
    #expect(throws: GPXError.empty) { try GPX.parse(Data("<gpx></gpx>".utf8)) }
}

@Test func gpxWrittenIsReadBack() throws {
    let path = RoutePath(points: line(metres: 300, pieces: 3), times: [0, 10, 30, 60])
    let data = GPX.write(name: "A & B <test>", path: path, waypoints: [paris], start: Date(timeIntervalSince1970: 1_700_000_000))
    let document = try GPX.parse(data)
    #expect(document.name == "A & B <test>")
    #expect(document.waypoints.count == 1)
    let back = try #require(document.primary).path
    #expect(back.points.count == 4)
    #expect(back.recordedTimes == [0, 10, 30, 60])
    #expect(abs(back.length - path.length) < 0.5)
}

// MARK: Player

@Test func aFixedPaceCoversTheDistanceInTheRightTime() {
    let path = RoutePath(points: line(metres: 1000))
    var player = RoutePlayer(path: path, pace: .fixed(10))
    #expect(abs(player.duration - 100) < 0.1)
    player.advance(by: 50)
    let half = player.sample()
    #expect(abs(half.distance - 500) < 1)
    #expect(abs(half.fraction - 0.5) < 0.01)
    #expect(abs(half.speed - 10) < 0.01)
    #expect(abs(half.bearing - 90) < 0.1)
    #expect(!player.isFinished)
    player.advance(by: 60)
    #expect(player.isFinished)
    #expect(player.sample().fraction > 0.999)
    #expect(player.sample().speed == 0)
}

@Test func theSpeedFactorMultipliesTheTimeAndTheSpeed() {
    var player = RoutePlayer(path: RoutePath(points: line(metres: 1000)), pace: .fixed(10))
    player.factor = 4
    player.advance(by: 10)
    #expect(abs(player.sample().distance - 400) < 1)
    #expect(abs(player.sample().speed - 40) < 0.01)
}

@Test func aRouteThatLoopsStartsAgain() {
    var player = RoutePlayer(path: RoutePath(points: line(metres: 1000)), pace: .fixed(10))
    player.repeatMode = .loop
    player.advance(by: 130)
    #expect(!player.isFinished)
    #expect(player.laps == 1)
    #expect(abs(player.sample().distance - 300) < 1)
    // a step longer than the route goes round it more than once
    player.advance(by: 250)
    #expect(player.laps == 3)
    #expect(abs(player.sample().distance - 800) < 1)
}

@Test func aRouteThatGoesBackAndForthTurnsAround() {
    var player = RoutePlayer(path: RoutePath(points: line(metres: 1000)), pace: .fixed(10))
    player.repeatMode = .backAndForth
    player.advance(by: 120)
    #expect(player.isReversed)
    let sample = player.sample()
    #expect(abs(sample.distance - 800) < 1)
    #expect(abs(sample.bearing - 270) < 0.1)
    player.advance(by: 100)
    #expect(!player.isReversed)
    #expect(abs(player.sample().distance - 200) < 1)
}

@Test func recordedTimesKeepTheStops() {
    // 100 m in 10 s, then 30 s without moving, then 100 m in 10 s
    let points = line(metres: 200, pieces: 2)
    let path = RoutePath(points: [points[0], points[1], points[1], points[2]], times: [0, 10, 40, 50])
    var player = RoutePlayer(path: path, pace: .recorded)
    #expect(player.duration == 50)
    player.advance(by: 25)
    let stopped = player.sample()
    #expect(abs(stopped.distance - 100) < 1)
    #expect(stopped.speed == 0)
    #expect(abs(stopped.bearing - 90) < 0.1)
    player.advance(by: 20)
    #expect(abs(player.sample().distance - 150) < 1)
    #expect(abs(player.sample().speed - 10) < 0.01)
}

@Test func changingThePaceKeepsThePlace() {
    var player = RoutePlayer(path: RoutePath(points: line(metres: 1000)), pace: .fixed(10))
    player.advance(by: 30)
    player.setPace(.fixed(20))
    #expect(abs(player.sample().distance - 300) < 1)
    #expect(abs(player.duration - 50) < 0.1)
    player.seek(fraction: 0.9)
    #expect(abs(player.sample().distance - 900) < 1)
    player.restart()
    #expect(player.sample().distance == 0)
}

@Test func aRecordedPaceNeedsTimesAndFallsBackToAWalk() {
    let player = RoutePlayer(path: RoutePath(points: line(metres: 140)), pace: .recorded)
    #expect(abs(player.duration - 100) < 0.1)
}

@Test func aPathThatGoesNowhereIsNotPlayable() {
    #expect(!RoutePath(points: []).isPlayable)
    #expect(!RoutePath(points: [paris]).isPlayable)
    #expect(!RoutePath(points: [paris, paris]).isPlayable)
    var player = RoutePlayer(path: RoutePath(points: [paris]), pace: .fixed(10))
    player.advance(by: 10)
    #expect(player.sample().point == paris)
}

@Test func timesThatGoBackAreMadeToStandStill() {
    let path = RoutePath(points: line(metres: 300, pieces: 3), times: [0, 20, 10, 30])
    #expect(path.recordedTimes == [0, 20, 20, 30])
    #expect(RoutePath(points: line(metres: 300, pieces: 3), times: [0, 1]).recordedTimes == nil)
}

// MARK: Noise

@Test func noiseWobblesAroundThePlaceAndIsTheSameForTheSameSeed() {
    let sample = LocationSample(point: paris, speed: 5, bearing: 10)
    var perfect = GPSNoise(meters: 0, seed: 1)
    #expect(perfect.apply(to: sample) == sample)
    var first = GPSNoise(meters: 8, seed: 42), second = GPSNoise(meters: 8, seed: 42)
    var farthest = 0.0
    for _ in 0..<200 {
        let a = first.apply(to: sample), b = second.apply(to: sample)
        #expect(a == b)
        #expect(a.speed == 5 && a.bearing == 10)
        farthest = max(farthest, Geo.distance(from: paris, to: a.point))
    }
    #expect(farthest > 2)
    #expect(farthest < 60)
}

// MARK: Routing

private func valhallaAnswer(_ legs: [[GeoPoint]]) -> Data {
    var legObjects: [[String: Any]] = []
    for points in legs {
        // one manoeuvre across the whole leg of 100 s, and an arrival
        legObjects.append([
            "shape": Polyline.encode(points),
            "maneuvers": [
                ["begin_shape_index": 0, "end_shape_index": points.count - 1, "time": 100.0, "length": 1.0],
                ["begin_shape_index": points.count - 1, "end_shape_index": points.count - 1, "time": 0, "length": 0]
            ]
        ])
    }
    return try! JSONSerialization.data(withJSONObject: ["trip": ["legs": legObjects]])
}

@Test func valhallaAnswerBecomesAPathWithTimes() throws {
    let first = line(metres: 1000, pieces: 4)
    let second = Array(line(metres: 2000, pieces: 4).dropFirst(0))
    let trip = try Routing.parse(valhallaAnswer([first, second]), status: 200)
    // the second leg starts where the first ended: that point is not there twice
    #expect(trip.points.count == first.count + second.count - 1)
    let times = try #require(trip.times)
    #expect(times.count == trip.points.count)
    #expect(times.first == 0)
    #expect(abs(times[2] - 50) < 0.5)
    #expect(abs(times.last! - 200) < 1e-6)
    #expect(zip(times, times.dropFirst()).allSatisfy { $0 <= $1 })
    #expect(trip.path.hasRecordedPace)
}

@Test func valhallaErrorsAreSaid() {
    let failure = Data(#"{"error_code":171,"error":"No suitable edges near location","status_code":400}"#.utf8)
    #expect(throws: RoutingError.server("No suitable edges near location")) { try Routing.parse(failure, status: 400) }
    #expect(throws: RoutingError.server("The routing server answered 502")) { try Routing.parse(Data("<html>".utf8), status: 502) }
    #expect(throws: RoutingError.badAnswer) { try Routing.parse(Data("{}".utf8), status: 200) }
}

@Test func theRouterIsAskedForTheRightRoadsAndTheRightPlaces() async throws {
    let requests = RequestLog()
    let routing = Routing(baseURL: URL(string: "https://valhalla.example")!) { request in
        requests.add(request)
        return (valhallaAnswer([line(metres: 500)]), 200)
    }
    _ = try await routing.route(through: [paris, london], profile: .bicycle)
    let request = try #require(requests.all.first)
    #expect(request.url?.absoluteString == "https://valhalla.example/route")
    #expect(request.httpMethod == "POST")
    let payload = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
    #expect(body["costing"] as? String == "bicycle")
    let locations = try #require(body["locations"] as? [[String: Double]])
    #expect(locations.count == 2)
    #expect(locations[0]["lat"] == 48.8584 && locations[0]["lon"] == 2.2945)
    await #expect(throws: RoutingError.tooFewPlaces) { try await routing.route(through: [paris], profile: .auto) }
}

@Test func straightLinesNeedNoServer() async throws {
    let routing = Routing { _ in
        Issue.record("the router must not be asked")
        return (Data(), 500)
    }
    let trip = try await routing.route(through: [paris, london], profile: .straight)
    #expect(trip.points == [paris, london])
    #expect(trip.times == nil)
}

@Test func placesAreFoundByName() throws {
    let json = """
    {"features":[
      {"geometry":{"coordinates":[2.2945,48.8584]},"properties":{"name":"Eiffel Tower","street":"Avenue Anatole France","housenumber":"5","city":"Paris","country":"France"}},
      {"geometry":{"coordinates":[2.3,48.8]},"properties":{"street":"Rue X","city":"Paris"}},
      {"geometry":{"coordinates":[500,48.8]},"properties":{"name":"Nowhere"}}
    ]}
    """
    let places = try PlaceSearch.parse(Data(json.utf8))
    #expect(places.count == 2)
    #expect(places[0].name == "Eiffel Tower")
    #expect(places[0].detail == "Avenue Anatole France 5, Paris, France")
    #expect(places[0].point == paris)
    #expect(places[1].name == "Rue X")
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func add(_ request: URLRequest) { lock.withLock { requests.append(request) } }
    var all: [URLRequest] { lock.withLock { requests } }
}

// MARK: Store

private func temporaryDirectory() -> String {
    let path = NSTemporaryDirectory() + "deckhand-location-\(UUID().uuidString)"
    return path
}

@Test func theSessionIsKeptAndReadBack() {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = LocationStore(directory: directory)
    #expect(store.loadSession() == LocationSession())
    var session = LocationSession()
    session.mode = .route
    session.pin = paris
    session.waypoints = [paris, london]
    session.path = [paris, london]
    session.times = [0, 100]
    session.profile = .bicycle
    session.fixedSpeed = 18
    session.speedFactor = 4
    session.repeatMode = .backAndForth
    session.origin = .file(id: "abc")
    session.mapCenter = paris
    session.mapZoom = 11.5
    store.save(session)
    #expect(store.loadSession() == session)
}

@Test func aSessionOfAnotherVersionStillOpens() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let json = #"{"mode":"route","pin":{"latitude":1,"longitude":2},"profile":"hovercraft","future":42,"fixedSpeed":"fast"}"#
    try Data(json.utf8).write(to: URL(fileURLWithPath: directory + "/session.json"))
    let session = LocationStore(directory: directory).loadSession()
    #expect(session.mode == .route)
    #expect(session.pin == GeoPoint(latitude: 1, longitude: 2))
    #expect(session.profile == .auto)
    #expect(session.fixedSpeed == 50)
}

@Test func importedFilesAreKeptOnceAndListedNewestFirst() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = LocationStore(directory: directory)
    let ride = Data(sampleGPX.utf8)
    let other = GPX.write(name: "Other", path: RoutePath(points: line(metres: 500)))
    let first = try store.add(gpx: ride, name: "Ride", kind: .imported, now: Date(timeIntervalSince1970: 1_000))
    _ = try store.add(gpx: other, name: "Other", kind: .saved, now: Date(timeIntervalSince1970: 2_000))
    #expect(store.history().map(\.name) == ["Other", "Ride"])
    #expect(first.hasPace)
    #expect(first.duration == 40)
    #expect(first.pointCount == 3)
    // the same file again comes back to the top and is not kept twice
    let again = try store.add(gpx: ride, name: "Ride again", kind: .imported, now: Date(timeIntervalSince1970: 3_000))
    #expect(again.id == first.id)
    #expect(store.history().map(\.name) == ["Ride again", "Other"])
    #expect(store.gpx(of: again) == ride)
    store.rename(again, to: "Renamed")
    #expect(store.history().first?.name == "Renamed")
    store.remove(again)
    #expect(store.history().map(\.name) == ["Other"])
    #expect(store.gpx(of: again) == nil)
    store.clearHistory()
    #expect(store.history().isEmpty)
    #expect(throws: GPXError.notGPX) { try store.add(gpx: Data("nope".utf8), name: "x", kind: .imported) }
}

@Test func theHistoryKeepsAHundredRoutes() throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = LocationStore(directory: directory)
    for index in 0..<(LocationStore.historyLimit + 3) {
        let path = RoutePath(points: line(metres: 100 + Double(index)))
        _ = try store.add(gpx: GPX.write(name: "R\(index)", path: path), name: "R\(index)", kind: .saved, now: Date(timeIntervalSince1970: Double(index)))
    }
    let entries = store.history()
    #expect(entries.count == LocationStore.historyLimit)
    #expect(entries.first?.name == "R102")
    #expect(!entries.contains { $0.name == "R0" })
}

// MARK: Commands

private let simulator = Device(id: "UDID-1", name: "iPhone 16 Pro", platform: .ios, osVersion: "iOS 18", state: .running)
private let emulator = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 35", state: .running, serial: "emulator-5554")
private let adbCommand = "/sdk/platform-tools/adb -s emulator-5554"

private func emulatorTools(_ runner: MockShellRunner, helper: HelperLocationState = HelperLocationState()) -> EmulatorTools {
    EmulatorTools(runner: runner, sdk: AndroidSDK(root: "/sdk"), avdHome: "/avd", namer: .live, temporaryDirectory: "/tmp", helperLocation: helper)
}

private let helperAnswer = "Broadcasting: Intent { act=com.deckhand.helper.SET_LOCATION }\nBroadcast completed: result=1"

@Test func anEmulatorWithoutTheHelperIsToldItsSpeedInKnotsAndItsHeight() async throws {
    let runner = MockShellRunner()
    let tools = emulatorTools(runner)
    try await tools.setLocation(emulator, sample: LocationSample(point: GeoPoint(latitude: 48.8584, longitude: 2.2945, elevation: 35), speed: 10, bearing: 90))
    try await tools.setLocation(emulator, sample: LocationSample(point: GeoPoint(latitude: 48.8584, longitude: 2.2945)))
    try await tools.setLocation(emulator, sample: LocationSample(point: GeoPoint(latitude: 0.00001, longitude: -0.5, elevation: 12.34)))
    // the helper is tried once, and not again while it is known not to be there
    #expect(runner.commands.count == 4)
    #expect(runner.commands[0].hasPrefix("\(adbCommand) shell appops set com.deckhand.helper android:mock_location allow; am broadcast"))
    #expect(Array(runner.commands.dropFirst()) == [
        "\(adbCommand) emu geo fix 2.2945 48.8584 35 10 19.44",
        "\(adbCommand) emu geo fix 2.2945 48.8584",
        "\(adbCommand) emu geo fix -0.5 0.00001 12.3"])
}

@Test func anEmulatorWithTheHelperGetsTheBearingToo() async throws {
    let runner = MockShellRunner()
    let sample = LocationSample(point: GeoPoint(latitude: 48.8584, longitude: 2.2945, elevation: 35), speed: 10, bearing: 90)
    let command = AndroidHelper.locationCommand(for: sample)
    #expect(command == "appops set com.deckhand.helper android:mock_location allow; am broadcast --receiver-foreground "
        + "-n com.deckhand.helper/.LocationReceiver -a com.deckhand.helper.SET_LOCATION --ed latitude 48.8584 --ed longitude 2.2945 "
        + "--ed altitude 35 --ed speed 10 --ed bearing 90")
    runner.responses["\(adbCommand) shell \(command)"] = .success(helperAnswer)
    let tools = emulatorTools(runner)
    try await tools.setLocation(emulator, sample: sample)
    try await tools.setLocation(emulator, sample: sample)
    #expect(runner.commands == ["\(adbCommand) shell \(command)", "\(adbCommand) shell \(command)"])
    #expect(AndroidHelper.locationCommand(for: LocationSample(point: GeoPoint(latitude: -1, longitude: -2))).hasSuffix("--ed latitude -1 --ed longitude -2"))
}

@Test func theHelperIsTriedAgainAfterAWhile() async throws {
    let state = HelperLocationState(retryAfter: 30)
    let start = Date(timeIntervalSince1970: 1000)
    #expect(state.shouldTry("emulator-5554", now: start))
    state.record("emulator-5554", worked: false, now: start)
    #expect(!state.shouldTry("emulator-5554", now: start.addingTimeInterval(10)))
    #expect(state.shouldTry("emulator-5555", now: start.addingTimeInterval(10)))
    #expect(state.shouldTry("emulator-5554", now: start.addingTimeInterval(31)))
    state.record("emulator-5554", worked: true, now: start.addingTimeInterval(31))
    #expect(state.shouldTry("emulator-5554", now: start.addingTimeInterval(32)))
}

@Test func releasingTheLocationTellsTheHelperAndOnlyIfItIsThere() async throws {
    let runner = MockShellRunner()
    let state = HelperLocationState()
    await emulatorTools(runner, helper: state).releaseLocation(emulator)
    #expect(runner.commands == ["\(adbCommand) shell \(AndroidHelper.clearLocationCommand)"])
    state.record("emulator-5554", worked: false)
    await emulatorTools(runner, helper: state).releaseLocation(emulator)
    #expect(runner.commands.count == 1)
}

@Test func aSimulatorThatMovesIsToldWhichWayItGoes() async throws {
    let runner = MockShellRunner()
    let tools = SimulatorTools(runner: runner)
    let point = GeoPoint(latitude: 48.8584, longitude: 2.2945)
    try await tools.setLocation(simulator, sample: LocationSample(point: point, speed: 10, bearing: 90))
    try await tools.setLocation(simulator, sample: LocationSample(point: point, speed: 0, bearing: 90))
    try await tools.setLocation(simulator, sample: LocationSample(point: point))
    #expect(runner.commands.count == 3)
    // heading east: the run starts west of the point, at the same latitude, and ends on it
    let start = runner.commands[0].split(separator: " ").map(String.init)
    #expect(start.starts(with: ["/usr/bin/xcrun", "simctl", "location", "UDID-1", "start", "--speed=10", "--interval=0.1"]))
    let from = try #require(GeoPoint.parse(start[start.count - 2])), to = try #require(GeoPoint.parse(start[start.count - 1]))
    #expect(to == GeoPoint(latitude: 48.8584, longitude: 2.2945))
    #expect(abs(Geo.bearing(from: from, to: to) - 90) < 0.1)
    #expect(runner.commands[1] == "/usr/bin/xcrun simctl location UDID-1 set 48.8584,2.2945")
    #expect(runner.commands[2] == runner.commands[1])
}

// MARK: View model

@MainActor
private struct Rig {
    let directory = temporaryDirectory()
    let runner = MockShellRunner()
    let requests = RequestLog()

    func model(answer: @escaping @Sendable (URLRequest) -> (Data, Int) = { _ in (valhallaAnswer([line(metres: 1000)]), 200) },
               sdk: Bool = true) -> LocationViewModel {
        let requests = requests
        return LocationViewModel(store: LocationStore(directory: directory), runner: runner,
                                 routingServer: { URL(string: "https://valhalla.example")! },
                                 fetch: { request in
                                     requests.add(request)
                                     return answer(request)
                                 },
                                 debounce: .milliseconds(1),
                                 locateSDK: { sdk ? AndroidSDK(root: "/sdk") : nil })
    }

    func cleanUp() { try? FileManager.default.removeItem(atPath: directory) }
}

@Test @MainActor func aPlaceIsSetOnEveryDeviceAndKept() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    model.setTargets([simulator, emulator])
    await model.setPoint(paris)
    // the emulator is first asked to take it through the helper, which the mock runner does not have
    #expect(Set(rig.runner.commands.filter { !$0.contains(" shell appops ") }) == [
        "/usr/bin/xcrun simctl location UDID-1 set 48.8584,2.2945",
        "\(adbCommand) emu geo fix 2.2945 48.8584"])
    #expect(model.pin == paris)
    #expect(model.message?.isError == false)
    model.saveNow()
    #expect(rig.model().pin == paris)
}

@Test @MainActor func aPlaceNeedsARunningDevice() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    await model.setPoint(paris)
    #expect(model.message?.isError == true)
    model.setTargets([simulator.withState(.stopped)])
    await model.setPoint(paris)
    #expect(model.message?.text == "Start a simulator or an emulator first")
    // a phone cannot be given a position this way
    model.setTargets([Device(id: "S", name: "Pixel", platform: .android, osVersion: "15", state: .running, serial: "S", isPhysical: true)])
    await model.setPoint(paris)
    #expect(rig.runner.commands.isEmpty)
    await model.setPoint(GeoPoint(latitude: 200, longitude: 0))
    #expect(model.message?.text == "That is not a place on Earth")
}

@Test @MainActor func aSimulatorCanBeClearedButAnEmulatorSaysItCannot() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    model.setTargets([simulator])
    await model.clear()
    #expect(rig.runner.commands == ["/usr/bin/xcrun simctl location UDID-1 clear"])
    model.setTargets([emulator])
    await model.clear()
    #expect(model.message?.text == "Android keeps its last position: set another one")
}

@Test @MainActor func clickingPlacesDrawsARouteThroughTheRouter() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    model.addWaypoint(paris)
    #expect(model.path == nil)
    #expect(model.routing == .idle)
    model.addWaypoint(london)
    #expect(model.routing == .loading)
    await model.waitForRouting()
    #expect(model.routing == .idle)
    #expect(model.path?.points.count == 11)
    #expect(model.hasRecordedPace)
    #expect(model.isPlayable)
    #expect(rig.requests.all.count == 1)
    // moving a place looks the way up again, and only the last of several quick changes is looked up
    model.moveWaypoint(1, to: GeoPoint(latitude: 49, longitude: 2))
    model.moveWaypoint(1, to: GeoPoint(latitude: 49.1, longitude: 2))
    await model.waitForRouting()
    #expect(rig.requests.all.count == 2)
    model.removeWaypoint(1)
    #expect(model.path == nil)
    model.clearRoute()
    #expect(model.waypoints.isEmpty)
}

@Test @MainActor func aRouteThatFailsSaysWhy() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model { _ in (Data(#"{"error":"No route found"}"#.utf8), 400) }
    model.addWaypoint(paris)
    model.addWaypoint(london)
    await model.waitForRouting()
    #expect(model.routing == .failed("No route found"))
    #expect(!model.isPlayable)
    // and straight lines do not need the router
    model.profile = .straight
    await model.waitForRouting()
    #expect(model.routing == .idle)
    #expect(model.path?.points == [paris, london])
}

@Test @MainActor func aRoutePlaysPausesAndEnds() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model { _ in (valhallaAnswer([line(metres: 1000)]), 200) }
    model.profile = .straight
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0))
    model.addWaypoint(Geo.destination(from: GeoPoint(latitude: 0, longitude: 0), bearing: 90, distance: 1000))
    await model.waitForRouting()
    model.fixedSpeed = 36 // 10 m/s
    model.setTargets([emulator])
    await model.play()
    #expect(model.playback == .playing)
    #expect(rig.runner.commands.count == 1)
    #expect(rig.runner.commands[0].hasPrefix("\(adbCommand) emu geo fix 0 0 0 10 "))
    await model.tick(elapsed: 30)
    #expect(abs((model.current?.distance ?? 0) - 300) < 1)
    #expect(rig.runner.commands.count == 2)
    model.pause()
    #expect(model.playback == .paused)
    await model.tick(elapsed: 30)
    #expect(rig.runner.commands.count == 2)
    await model.resume()
    #expect(model.playback == .playing)
    model.speedFactor = 10
    await model.tick(elapsed: 100)
    #expect(model.playback == .finished)
    #expect(model.message?.text == "The route is over")
    // playing again after the end starts over
    await model.play()
    #expect(model.playback == .playing)
    #expect(model.current?.distance == 0)
    model.stop()
    #expect(model.playback == .idle)
    #expect(model.current == nil)
}

@Test @MainActor func seekingMovesTheDeviceAtOnce() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    model.profile = .straight
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0))
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0.01))
    await model.waitForRouting()
    model.setTargets([simulator])
    await model.seek(to: 0.5)
    #expect(model.playback == .paused)
    #expect(rig.runner.commands == ["/usr/bin/xcrun simctl location UDID-1 set 0,0.005"])
}

private struct RefusingRunner: ShellRunner {
    func run(_ executable: String, _ arguments: [String]) async throws -> String {
        throw ShellError(command: "simctl", exitCode: 1, stderr: "Invalid device")
    }

    func launchDetached(_ executable: String, _ arguments: [String], failureWindow: Duration) async throws {}
}

@Test @MainActor func aRouteThatCannotBeDeliveredPausesAfterThreeTries() async {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let model = LocationViewModel(store: LocationStore(directory: directory), runner: RefusingRunner(),
                                  fetch: { _ in (Data(), 500) }, debounce: .milliseconds(1), locateSDK: { nil })
    model.profile = .straight
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0))
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0.1))
    await model.waitForRouting()
    model.setTargets([simulator])
    await model.play()
    #expect(model.playback == .playing)
    #expect(model.message?.text == "Invalid device")
    await model.tick(elapsed: 1)
    #expect(model.playback == .playing)
    await model.tick(elapsed: 1)
    #expect(model.playback == .paused)
    #expect(model.message?.text == "Paused: the devices did not take the position")
}

@Test @MainActor func playingNeedsARouteAndADevice() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    await model.play()
    #expect(model.message?.isError == true)
    model.profile = .straight
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0))
    model.addWaypoint(GeoPoint(latitude: 0, longitude: 0.1))
    await model.waitForRouting()
    await model.play()
    #expect(model.message?.text == "No device to move")
    #expect(model.playback == .idle)
}

@Test @MainActor func theLastRouteComesBackAfterARestart() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model()
    model.addWaypoint(paris)
    model.addWaypoint(london)
    await model.waitForRouting()
    model.fixedSpeed = 90
    model.speedFactor = 3
    model.repeatMode = .loop
    model.mode = .route
    model.mapMoved(center: london, zoom: 9)
    model.saveNow()
    let restored = rig.model()
    #expect(restored.mode == .route)
    #expect(restored.waypoints == [paris, london])
    #expect(restored.path == model.path)
    #expect(restored.fixedSpeed == 90 && restored.speedFactor == 3 && restored.repeatMode == .loop)
    #expect(restored.mapCenter == london && restored.mapZoom == 9)
    #expect(restored.isPlayable)
    // it does not ask the router again by itself
    #expect(rig.requests.all.count == 1)
}

@Test @MainActor func importedGPXGoesToTheHistoryAndPlaysAtItsOwnPace() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    try FileManager.default.createDirectory(atPath: rig.directory, withIntermediateDirectories: true)
    let file = URL(fileURLWithPath: rig.directory + "/ride.gpx")
    try Data(sampleGPX.utf8).write(to: file)
    let model = rig.model()
    await model.importGPX(at: file)
    #expect(model.mode == .route)
    #expect(model.history.count == 1)
    #expect(model.routeName == "Morning ride")
    #expect(model.pace == .recorded)
    #expect(model.hasRecordedPace)
    #expect(model.routeDuration == 40)
    #expect(model.origin == .file(id: model.history[0].id))
    #expect(model.waypoints.count == 2)
    // a route from a file is not edited by a click: the map is told to put things back
    let refreshed = model.refreshRevision
    model.addWaypoint(paris)
    #expect(model.waypoints.count == 2)
    #expect(model.refreshRevision == refreshed + 1)
    // it is still there after a restart
    model.saveNow()
    let restored = rig.model()
    #expect(restored.path == model.path)
    #expect(restored.origin == model.origin)
    // clearing it frees the map for another
    model.clearRoute()
    #expect(model.path == nil)
    model.open(model.history[0])
    #expect(model.path?.points.count == 3)
    model.removeFromHistory(model.history[0])
    #expect(model.history.isEmpty)
    // a file that is not a GPX is refused, and says so
    let junk = URL(fileURLWithPath: rig.directory + "/junk.gpx")
    try Data("hello".utf8).write(to: junk)
    await model.importGPX(at: junk)
    #expect(model.message?.isError == true)
    #expect(model.history.isEmpty)
}

@Test @MainActor func aFileWithOnlyWaypointsBecomesARouteForTheRouter() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    try FileManager.default.createDirectory(atPath: rig.directory, withIntermediateDirectories: true)
    let file = URL(fileURLWithPath: rig.directory + "/places.gpx")
    try Data(#"<gpx><wpt lat="48.85" lon="2.29"/><wpt lat="48.86" lon="2.35"/></gpx>"#.utf8).write(to: file)
    let model = rig.model()
    await model.importGPX(at: file)
    await model.waitForRouting()
    #expect(model.waypoints.count == 2)
    #expect(model.origin == .drawn)
    #expect(model.isPlayable)
}

@Test @MainActor func aDrawnRouteCanBeSavedAndReversed() async {
    let rig = Rig()
    defer { rig.cleanUp() }
    let model = rig.model { _ in (valhallaAnswer([line(metres: 1000, pieces: 4)]), 200) }
    model.addWaypoint(paris)
    model.addWaypoint(london)
    await model.waitForRouting()
    let before = model.path
    let entry = model.saveRoute(named: "Commute")
    #expect(entry?.name == "Commute")
    #expect(model.history.first?.kind == .saved)
    #expect(model.origin == .file(id: entry?.id ?? ""))
    // a route of the history is reversed in place, with its times
    model.reverseRoute()
    let reversed = model.path
    #expect(reversed?.points == before?.points.reversed())
    #expect(reversed?.recordedTimes?.first == 0)
    #expect(abs((reversed?.duration ?? 0) - (before?.duration ?? 1)) < 1e-9)
    #expect(model.gpxData(name: nil) != nil)
}
