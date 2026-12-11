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
