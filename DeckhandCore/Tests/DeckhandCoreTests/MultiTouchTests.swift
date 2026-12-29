import CoreGraphics
import Foundation
import Testing
@testable import DeckhandCore

private let phone = CGSize(width: 400, height: 800)

@Test func commandAloneIsAPinchAndWithShiftAPan() {
    #expect(MultiTouchMode(command: true, shift: false) == .pinch)
    #expect(MultiTouchMode(command: true, shift: true) == .pan)
    #expect(MultiTouchMode(command: false, shift: true) == nil)
    #expect(MultiTouchMode(command: false, shift: false) == nil)
}

@Test func theSecondFingerOfAPinchIsTheFirstMirroredThroughTheCentre() {
    let pair = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.8, y: 0.3))
    #expect(pair.first == CGPoint(x: 0.8, y: 0.3))
    #expect(abs(pair.second.x - 0.2) < 1e-9 && abs(pair.second.y - 0.7) < 1e-9)
    #expect(abs(pair.centre.x - 0.5) < 1e-9 && abs(pair.centre.y - 0.5) < 1e-9)
}

@Test func aPointerOutsideThePictureIsHeldAtItsEdge() {
    let pair = MultiTouchMode.pinch.pair(at: CGPoint(x: 1.4, y: -0.2))
    #expect(pair.first == CGPoint(x: 1, y: 0))
    #expect(pair.second == CGPoint(x: 0, y: 1))
}

@Test func fingersNeverLandOnTheSamePoint() {
    let atCentre = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.5, y: 0.5))
    #expect(abs(atCentre.spread(in: CGSize(width: 1, height: 1)) - MultiTouchMode.minimumSpread) < 1e-9)
    #expect(atCentre.first.y == atCentre.second.y)   // with no direction yet, the fingers lie flat
    // near the centre the pair keeps the direction of the pointer
    let near = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.5, y: 0.51))
    #expect(near.first.y > near.second.y)
    #expect(abs(near.spread(in: CGSize(width: 1, height: 1)) - MultiTouchMode.minimumSpread) < 1e-9)
}

@Test func theFingersOfAPanStaySideBySideOnThePointer() {
    let pair = MultiTouchMode.pan.pair(at: CGPoint(x: 0.5, y: 0.25))
    #expect(pair.first.y == 0.25 && pair.second.y == 0.25)
    #expect(abs(pair.second.x - pair.first.x - MultiTouchMode.panGap) < 1e-9)
    #expect(abs(pair.centre.x - 0.5) < 1e-9)
}

@Test func aPanSlidesAlongASideInsteadOfLeavingTheScreen() {
    let left = MultiTouchMode.pan.pair(at: CGPoint(x: 0, y: 0.5))
    #expect(left.first.x == 0 && abs(left.second.x - MultiTouchMode.panGap) < 1e-9)
    let right = MultiTouchMode.pan.pair(at: CGPoint(x: 1, y: 0.5))
    #expect(right.second.x == 1 && abs(right.first.x - (1 - MultiTouchMode.panGap)) < 1e-9)
}

@Test func spreadAndAngleAreMeasuredOnThePicturesOwnPixels() {
    let pair = TouchPair(first: CGPoint(x: 0.25, y: 0.5), second: CGPoint(x: 0.75, y: 0.5))
    #expect(pair.spread(in: phone) == 200)
    #expect(pair.angle(in: phone) == 0)
    let upright = TouchPair(first: CGPoint(x: 0.5, y: 0.25), second: CGPoint(x: 0.5, y: 0.75))
    #expect(upright.spread(in: phone) == 400)
    #expect(abs(upright.angle(in: phone) - .pi / 2) < 1e-9)
}

@Test func spreadingTheFingersZoomsInAndClosingThemZoomsOut() {
    let start = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.6, y: 0.5))
    let wider = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.9, y: 0.5))
    let narrower = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.55, y: 0.5))
    #expect(abs(wider.change(from: start, in: phone).scale - 4) < 1e-9)
    #expect(abs(narrower.change(from: start, in: phone).scale - 0.5) < 1e-9)
    #expect(abs(wider.change(from: start, in: phone).rotation) < 1e-9)
}

@Test func goingRoundTheCentreRotatesWithoutScaling() {
    // a square picture, so a quarter turn of the pointer is a quarter turn of the fingers
    let square = CGSize(width: 500, height: 500)
    let start = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.8, y: 0.5))
    let turned = MultiTouchMode.pinch.pair(at: CGPoint(x: 0.5, y: 0.8))
    let change = turned.change(from: start, in: square)
    #expect(abs(change.scale - 1) < 1e-9)
    #expect(abs(change.rotation - 90) < 1e-9)   // clockwise on a screen, whose y goes down
    let back = start.change(from: turned, in: square)
    #expect(abs(back.rotation + 90) < 1e-9)
}

@Test func aTurnIsReportedTheShortWay() {
    let square = CGSize(width: 100, height: 100)
    let start = TouchPair(first: CGPoint(x: 0.9, y: 0.5), second: CGPoint(x: 0.1, y: 0.5))
    let end = TouchPair(first: CGPoint(x: 0.9, y: 0.45), second: CGPoint(x: 0.1, y: 0.55))
    #expect(abs(start.change(from: end, in: square).rotation) < 180)
    #expect(abs(end.change(from: start, in: square).rotation) < 20)
}

@Test func twoFingersOfASimulatorTravelInOneMessage() throws {
    let message = SimulatorInputSession.touch2Message(.move, first: (10, 20), second: (30, 40), width: 100, height: 200)
    let session = SimulatorInputSession(executable: "/bin/false", udid: "X")
    let line = String(decoding: session.encode(message)!, as: UTF8.self)
    #expect(line == "{\"height\":200,\"type\":\"touch2-move\",\"width\":100,\"x1\":10,\"x2\":30,\"y1\":20,\"y2\":40}\n")
}

@Test func theSecondFingerOfAnAndroidTouchHasAnIdOfItsOwn() {
    let first = [UInt8](ScrcpyControl.touch(.down, x: 1, y: 2, width: 3, height: 4))
    let second = [UInt8](ScrcpyControl.touch(.down, x: 1, y: 2, width: 3, height: 4, finger: 1))
    #expect(first[2..<10] == [255, 255, 255, 255, 255, 255, 255, 254])   // scrcpy's generic finger, -2
    #expect(second[2..<10] == [255, 255, 255, 255, 255, 255, 255, 253])  // its virtual finger, -3
    #expect(first[10...] == second[10...])
}

// MARK: Trackpad

@Test func aTrackpadPinchStartsAroundThePointer() {
    let pinch = TrackpadPinch(at: CGPoint(x: 0.5, y: 0.5), in: phone)
    #expect(pinch.pair.centre == CGPoint(x: 0.5, y: 0.5))
    // the fingers start flat, at a distance on both sides of the pointer that is the same on screen on both axes
    #expect(pinch.pair.first.y == pinch.pair.second.y)
    let spread = pinch.pair.spread(in: phone)
    #expect(abs(spread - 2 * TrackpadPinch.startRadius * 400) < 1e-6)
}

@Test func pinchingOutAndInScalesTheDistanceBetweenTheFingers() {
    var pinch = TrackpadPinch(at: CGPoint(x: 0.5, y: 0.5), in: phone)
    let start = pinch.pair
    pinch.magnify(by: 0.5)
    let out = pinch.pair.change(from: start, in: phone)
    #expect(abs(out.scale - 1.5) < 1e-9 && abs(out.rotation) < 1e-9)
    pinch.magnify(by: -1.0 / 3)
    #expect(abs(pinch.pair.change(from: start, in: phone).scale - 1) < 1e-9)
}

@Test func rotatingOnTheTrackpadTurnsThePairTheWayTheHandTurns() {
    var pinch = TrackpadPinch(at: CGPoint(x: 0.5, y: 0.5), in: phone)
    let start = pinch.pair
    pinch.rotate(byDegrees: 30)   // counterclockwise
    let change = pinch.pair.change(from: start, in: phone)
    #expect(abs(change.rotation + 30) < 1e-9)   // the screen counts clockwise
    #expect(abs(change.scale - 1) < 1e-9)
    // counterclockwise: the finger that was on the right goes up on the screen
    #expect(pinch.pair.first.y < 0.5)
}

@Test func theFingersOfATrackpadPinchStayOnTheScreen() {
    var pinch = TrackpadPinch(at: CGPoint(x: 0.9, y: 0.5), in: phone)
    for _ in 0..<20 { pinch.magnify(by: 0.5) }
    let pair = pinch.pair
    for finger in [pair.first, pair.second] {
        #expect((0...1).contains(finger.x) && (0...1).contains(finger.y))
    }
    #expect(pair.spread(in: phone) > 0)
}

@Test func aTrackpadPinchNeverClosesToOnePoint() {
    var pinch = TrackpadPinch(at: CGPoint(x: 0.5, y: 0.5), in: phone)
    for _ in 0..<20 { pinch.magnify(by: -0.5) }
    #expect(abs(pinch.pair.spread(in: phone) - 2 * TrackpadPinch.minimumRadius * 400) < 1e-6)
}

@Test func aPinchBeginningAtAnEdgeStartsInsideTheScreen() {
    let pinch = TrackpadPinch(at: CGPoint(x: 0, y: 1), in: phone)
    let pair = pinch.pair
    for finger in [pair.first, pair.second] {
        #expect((0...1).contains(finger.x) && (0...1).contains(finger.y))
    }
}

@Test func aTrackpadScrollMovesTheFingerByThePointsItScrolled() {
    var scroll = TrackpadScroll(at: CGPoint(x: 0.5, y: 0.5))
    scroll.scroll(byX: 40, y: -80, in: phone)
    #expect(abs(scroll.point.x - 0.6) < 1e-9 && abs(scroll.point.y - 0.4) < 1e-9)
}

@Test func aTrackpadScrollStopsAtTheEdgeOfThePicture() {
    var scroll = TrackpadScroll(at: CGPoint(x: 0.5, y: 0.9))
    scroll.scroll(byX: -1000, y: 1000, in: phone)
    #expect(scroll.point == CGPoint(x: 0, y: 1))
}

// MARK: Assistants

@Test func aPinchOpensTheFingersAroundItsCentre() {
    let gesture = TwoFingerGesture(centre: (CGPoint(x: 500, y: 800), CGPoint(x: 500, y: 800)), distance: (100, 300))
    #expect(gesture.start.first == CGPoint(x: 450, y: 800) && gesture.start.second == CGPoint(x: 550, y: 800))
    #expect(gesture.end.first == CGPoint(x: 350, y: 800) && gesture.end.second == CGPoint(x: 650, y: 800))
    #expect(gesture.pair(at: 0.5).centre == CGPoint(x: 500, y: 800))
    #expect(abs(gesture.pair(at: 0.5).spread(in: CGSize(width: 1, height: 1)) - 200) < 1e-9)
}

@Test func aRotationGoesRoundTheCentreAtTheSameDistance() {
    let gesture = TwoFingerGesture(centre: (CGPoint(x: 500, y: 500), CGPoint(x: 500, y: 500)), distance: (200, 200), rotation: 90)
    let square = CGSize(width: 1, height: 1)
    for step in stride(from: 0.0, through: 1.0, by: 0.25) {
        #expect(abs(gesture.pair(at: step).spread(in: square) - 200) < 1e-9)
    }
    // clockwise on the screen (y down): the first finger, on the left, goes up
    #expect(abs(gesture.end.first.x - 500) < 1e-9 && abs(gesture.end.first.y - 400) < 1e-9)
    #expect(abs(gesture.end.change(from: gesture.start, in: square).rotation - 90) < 1e-9)
}

@Test func aTwoFingerSwipeMovesTheCentreAndKeepsTheFingersApart() {
    let gesture = TwoFingerGesture(centre: (CGPoint(x: 300, y: 1000), CGPoint(x: 300, y: 400)), distance: (120, 120))
    #expect(gesture.pair(at: 1).centre == CGPoint(x: 300, y: 400))
    #expect(gesture.pair(at: 0.5).first == CGPoint(x: 240, y: 700) && gesture.pair(at: 0.5).second == CGPoint(x: 360, y: 700))
    #expect(gesture.pair(at: 2) == gesture.pair(at: 1))
}

private func recordingBaguette(in directory: String) throws -> (path: String, log: String) {
    let log = directory + "/input.log", script = directory + "/baguette"
    try """
    #!/bin/sh
    while IFS= read -r line; do
      echo "$line" >> "\(log)"
      echo '{"ok":true}'
    done
    """.write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    return (script, log)
}

@Test func twoFingersOnASimulatorGoDownMoveAndLiftTogether() async throws {
    let directory = NSTemporaryDirectory() + "bb-two-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fake = try recordingBaguette(in: directory)
    let runner = MockShellRunner()
    runner.responses["/usr/bin/xcrun simctl spawn U notifyutil -g com.apple.coredevice.dtuhidd.active"] =
        .success("com.apple.coredevice.dtuhidd.active 0\n")
    let device = Device(id: "U", name: "iPhone", platform: .ios, osVersion: "27.0", state: .running)
    let screen = DeviceScreen(runner: runner, locateSDK: { nil })
    screen.geometry.remember(ScreenSize(width: 1000, height: 2000), of: device)
    let input = DeviceInput(runner: runner, screen: screen, locateBaguette: { fake.path }, locateSDK: { nil })
    defer { input.stop() }

    let gesture = TwoFingerGesture(centre: (CGPoint(x: 500, y: 1000), CGPoint(x: 500, y: 1000)), distance: (100, 400))
    try await input.twoFingers(device, gesture, duration: .milliseconds(100))

    // a script that was just written takes a moment to start: the lines are there once it has read them
    var text = ""
    for _ in 0..<100 where !text.contains("touch2-up") {
        try await Task.sleep(for: .milliseconds(100))
        text = (try? String(contentsOfFile: fake.log, encoding: .utf8)) ?? ""
    }

    let lines = text.split(whereSeparator: \.isNewline).map(String.init)
    let touches = lines.filter { $0.contains("touch2-") }
    #expect(touches.first?.contains("touch2-down") == true && touches.first?.contains("\"x1\":450") == true)
    #expect(touches.last?.contains("touch2-up") == true && touches.last?.contains("\"x1\":300") == true && touches.last?.contains("\"x2\":700") == true)
    #expect(touches.dropFirst().dropLast().allSatisfy { $0.contains("touch2-move") })
    #expect(touches.count >= 6)
}
