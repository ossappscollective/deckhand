import Foundation
import Testing
@testable import DeckhandCore

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

private func recorder(_ clock: Clock, screen: ScreenTree? = nil) -> FlowRecorder {
    var recorder = FlowRecorder(now: { clock.now })
    recorder.setScreen(screen)
    return recorder
}

private let login = ScreenTree(size: ScreenSize(width: 1000, height: 2000), app: "com.example", elements: [
    ScreenElement(role: "Button", label: "Sign in", identifier: "com.example:id/login", x: 100, y: 800, width: 800, height: 160,
                  interactive: true),
    ScreenElement(role: "Text", label: "Sign in", x: 100, y: 200, width: 800, height: 100),
    ScreenElement(role: "Button", label: "Forgot", x: 100, y: 1000, width: 400, height: 100, interactive: true),
    ScreenElement(role: "Button", label: "Menu", x: 0, y: 0, width: 100, height: 100, interactive: true),
    ScreenElement(role: "Button", label: "Menu", x: 900, y: 0, width: 100, height: 100, interactive: true),
    ScreenElement(role: "Image", x: 100, y: 1200, width: 100, height: 100)
])

@Suite("Flow recording")
struct FlowRecorderTests {
    @Test("a finger that goes down and up in the same place is a tap, and one that stays is a press and hold")
    func taps() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.pointer(.down, x: 0.5, y: 0.5)
        clock.advance(0.1)
        recorder.pointer(.up, x: 0.505, y: 0.5)
        recorder.pointer(.down, x: 0.2, y: 0.3)
        clock.advance(1)
        recorder.pointer(.up, x: 0.2, y: 0.3)
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.5)), .longPress(FlowTarget(x: 0.2, y: 0.3))])
    }

    @Test("a finger that moves is a swipe, with the time it took")
    func swipes() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.pointer(.down, x: 0.5, y: 0.8)
        recorder.pointer(.move, x: 0.5, y: 0.5)
        clock.advance(0.35)
        recorder.pointer(.up, x: 0.5, y: 0.2)
        #expect(recorder.steps == [.swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, durationMs: 350)])
    }

    @Test("letters typed one after the other are one text, and a deleted one was never typed")
    func typing() {
        let clock = Clock()
        var recorder = recorder(clock)
        for letter in ["h", "e", "l", "p"] {
            recorder.type(letter)
            clock.advance(0.2)
        }
        recorder.key(.backspace)
        recorder.type("l")
        recorder.type("o")
        #expect(recorder.steps == [.type("hello")])
        // and a key that is not a deletion is a step
        recorder.key(.enter)
        #expect(recorder.steps == [.type("hello"), .key(.enter)])
    }

    @Test("typing that stops for a while goes on as a new text")
    func typingGap() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.type("a")
        clock.advance(FlowRecorder.typingGap + 1)
        recorder.type("b")
        #expect(recorder.steps == [.type("a"), .wait(ms: 4000), .type("b")])
    }

    @Test("a pause longer than a moment is a wait, in half seconds and never more than ten")
    func waits() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.tap(x: 0.1, y: 0.1)
        clock.advance(0.9)
        recorder.tap(x: 0.2, y: 0.2)
        clock.advance(2.2)
        recorder.tap(x: 0.3, y: 0.3)
        clock.advance(60)
        recorder.key(.home)
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.1, y: 0.1)), .tap(FlowTarget(x: 0.2, y: 0.2)), .wait(ms: 2000),
                                   .tap(FlowTarget(x: 0.3, y: 0.3)), .wait(ms: 10_000), .key(.home)])
    }

    @Test("pauses are left out when they are an AI's thinking and not a screen's")
    func pausesOff() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.notesPauses = false
        recorder.tap(x: 0.1, y: 0.1)
        clock.advance(8)
        recorder.tap(x: 0.2, y: 0.2)
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.1, y: 0.1)), .tap(FlowTarget(x: 0.2, y: 0.2))])
    }

    @Test("a tap says the element that was under it, by its id, and by its text when only that element has it")
    func elements() {
        let clock = Clock()
        var recorder = recorder(clock, screen: login)
        // the button: (500, 880). The title says “Sign in” too, so the text alone would not say which
        recorder.tap(x: 0.5, y: 0.44)
        // the next is on a screen read after the first, which is the same here
        clock.advance(2)
        recorder.setScreen(login)
        recorder.tap(x: 0.3, y: 0.54)   // Forgot: (300, 1080), the one with that text
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44, id: "com.example:id/login")), .wait(ms: 2000),
                                   .tap(FlowTarget(x: 0.3, y: 0.54, text: "Forgot"))])
    }

    @Test("a text two elements share does not say which one, so then the point is what is kept")
    func ambiguous() {
        let clock = Clock()
        var recorder = recorder(clock, screen: login)
        recorder.tap(x: 0.05, y: 0.025)   // the first Menu
        recorder.tap(x: 0.15, y: 0.6)     // the image with no name
        recorder.tap(x: 0.8, y: 0.9)      // nothing
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.05, y: 0.025)), .tap(FlowTarget(x: 0.15, y: 0.6)),
                                   .tap(FlowTarget(x: 0.8, y: 0.9))])
    }

    @Test("a tap of an AI, already whole, is recorded as one")
    func whole() {
        let clock = Clock()
        var recorder = recorder(clock, screen: login)
        recorder.tap(x: 0.3, y: 0.525, hold: 0.8)   // Forgot, held
        #expect(recorder.steps == [.longPress(FlowTarget(x: 0.3, y: 0.525, text: "Forgot"))])
    }

    @Test("a tap that comes before the screen has been read is told what it was on when the read comes")
    func lateRead() {
        let clock = Clock()
        var recorder = recorder(clock)
        let began = clock.now
        clock.advance(1)
        recorder.tap(x: 0.5, y: 0.44)     // the read began before it, and has not come back
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44))])
        clock.advance(1)
        // the read was over before the tap began: it was told late
        recorder.setScreen(login, startedAt: began, endedAt: began.addingTimeInterval(0.5))
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44, id: "com.example:id/login"))])
    }

    @Test("a read that was not over when the tap began may hold the screen the tap led to, and says nothing")
    func readThatStraddlesTheTap() {
        let clock = Clock()
        var recorder = recorder(clock)
        let began = clock.now
        clock.advance(1)
        let tapped = clock.now
        recorder.tap(x: 0.5, y: 0.44)
        clock.advance(0.2)
        // began before the tap, over after it: the screen may be the next one
        recorder.setScreen(login, startedAt: began, endedAt: tapped.addingTimeInterval(0.1))
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44))])
        // nor is one that is over after, for the step that came after
        var after = FlowRecorder(now: { clock.now })
        after.setScreen(login, startedAt: clock.now, endedAt: clock.now.addingTimeInterval(0.3))
        clock.advance(0.1)
        after.tap(x: 0.5, y: 0.44)   // the read is not over yet, as the tap is made
        #expect(after.steps == [.tap(FlowTarget(x: 0.5, y: 0.44))])
    }

    @Test("a tap is told by the last read that fits it, and not by a newer one that came before it was told of")
    func olderRead() {
        let clock = Clock()
        var recorder = recorder(clock)
        let start = clock.now
        clock.advance(1)
        recorder.setScreen(login, startedAt: start.addingTimeInterval(0.2), endedAt: start.addingTimeInterval(0.25))
        let tapped = clock.now
        clock.advance(0.5)
        // the screen the tap led to, read after it began and before it was told of
        recorder.setScreen(ScreenTree(size: ScreenSize(width: 1000, height: 2000), app: nil, elements: []),
                           startedAt: tapped.addingTimeInterval(0.1), endedAt: tapped.addingTimeInterval(0.2))
        recorder.tap(x: 0.5, y: 0.44, began: tapped)
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44, id: "com.example:id/login"))])
    }

    @Test("a tap told of late uses the time it was done, so a read made in between is not of what it led to")
    func toldLate() {
        let clock = Clock()
        var recorder = recorder(clock)
        let done = clock.now
        clock.advance(0.4)
        // a read made after the tap was done, before it was told of
        recorder.setScreen(login, startedAt: done.addingTimeInterval(0.1), endedAt: done.addingTimeInterval(0.3))
        recorder.tap(x: 0.5, y: 0.44, began: done)
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44))])
    }

    @Test("a read that began after the tap, or before the step before it, says nothing of what the tap was on")
    func wrongScreen() {
        let clock = Clock()
        var recorder = recorder(clock)
        clock.advance(1)
        recorder.tap(x: 0.5, y: 0.44)
        let afterFirst = clock.now
        clock.advance(2)
        recorder.tap(x: 0.3, y: 0.54)
        // a read that began between the two taps is of the screen the second was on, not the first
        recorder.setScreen(login, startedAt: afterFirst.addingTimeInterval(0.9))
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.5, y: 0.44)), .wait(ms: 2000), .tap(FlowTarget(x: 0.3, y: 0.54, text: "Forgot"))])
        // and one that began after the second tap is of the screen it led to
        var later = recorder
        clock.advance(1)
        later.setScreen(login, startedAt: clock.now)
        #expect(later.steps == recorder.steps)
    }

    @Test("a tap on a button that says nothing is told by the text inside it, unless the button is the page")
    func buttonWithText() {
        let clock = Clock()
        let screen = ScreenTree(size: ScreenSize(width: 1000, height: 2000), app: nil, elements: [
            ScreenElement(role: "ScrollView", x: 0, y: 0, width: 1000, height: 2000, interactive: true),
            ScreenElement(role: "ViewGroup", x: 100, y: 800, width: 800, height: 160, interactive: true),
            ScreenElement(role: "TextView", label: "Continue", x: 400, y: 850, width: 200, height: 60),
            ScreenElement(role: "TextView", label: "Far", x: 20, y: 1900, width: 100, height: 50)
        ])
        var recorder = recorder(clock, screen: screen)
        recorder.tap(x: 0.15, y: 0.41)    // the button's padding: (150, 820)
        recorder.tap(x: 0.5, y: 0.9)      // the page: nothing in it is a button
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.15, y: 0.41, text: "Continue")), .tap(FlowTarget(x: 0.5, y: 0.9))])
    }

    @Test("what is behind a button is not the button: a list under a sheet gives the sheet's button no name of its own")
    func coveredList() {
        let clock = Clock()
        let screen = ScreenTree(size: ScreenSize(width: 1000, height: 2000), app: nil, elements: [
            ScreenElement(role: "RecyclerView", x: 0, y: 0, width: 1000, height: 2000, interactive: true),
            ScreenElement(role: "ViewGroup", identifier: "row", x: 0, y: 1000, width: 1000, height: 200, interactive: true),
            ScreenElement(role: "TextView", label: "John", identifier: "atext", x: 50, y: 1050, width: 300, height: 100),
            ScreenElement(role: "ViewGroup", x: 800, y: 1020, width: 150, height: 150, interactive: true)   // a button on top, no words
        ])
        var recorder = recorder(clock, screen: screen)
        recorder.tap(x: 0.875, y: 0.545)   // the button on top, (875, 1090)
        clock.advance(1)
        recorder.setScreen(screen)
        recorder.tap(x: 0.2, y: 0.545)     // the row's text, (200, 1090): the row takes the tap
        #expect(recorder.steps == [.tap(FlowTarget(x: 0.875, y: 0.545)),
                                   .tap(FlowTarget(x: 0.2, y: 0.545, text: "John", id: "row"))])
    }

    @Test("a read made while a swipe's list is still moving is not of the screen the next tap is on")
    func fling() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.3)
        let swiped = clock.now
        #expect(recorder.readyAt == swiped.addingTimeInterval(recorder.settleAfterSwipe))
        clock.advance(3)
        recorder.tap(x: 0.5, y: 0.44)
        // read 0.2 s after the swipe: the list was still moving
        recorder.setScreen(login, startedAt: swiped.addingTimeInterval(0.2))
        #expect(recorder.steps.last == .tap(FlowTarget(x: 0.5, y: 0.44)))
        // read after the screen settled
        var settled = recorder
        settled.setScreen(login, startedAt: swiped.addingTimeInterval(recorder.settleAfterSwipe))
        #expect(settled.steps.last == .tap(FlowTarget(x: 0.5, y: 0.44, id: "com.example:id/login")))
    }

    @Test("a React Native screen: a test id on a view inside the button, a button described as the text on it, a list that scrolls")
    func reactNative() throws {
        // nodes of a real dump of a React Native app, cut down
        let xml = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
            <hierarchy rotation="0">
              <node text="" resource-id="" class="android.widget.FrameLayout" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[0,0][1080,2400]">
                <node text="" resource-id="" class="android.widget.ScrollView" package="com.app" content-desc="" clickable="false" scrollable="true" bounds="[0,520][1080,1500]">
                  <node text="" resource-id="" class="android.view.ViewGroup" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[0,520][1080,900]">
                    <node text="Semaine" resource-id="" class="android.widget.TextView" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[179,580][308,628]" />
                  </node>
                </node>
                <node NAF="true" text="" resource-id="" class="android.view.ViewGroup" package="com.app" content-desc="" clickable="true" scrollable="false" bounds="[42,95][116,200]">
                  <node text="" resource-id="back" class="android.view.ViewGroup" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[42,95][116,200]" />
                </node>
                <node text="" resource-id="" class="android.view.View" package="com.app" content-desc="Mois" clickable="true" scrollable="false" bounds="[392,247][689,362]">
                  <node text="Mois" resource-id="" class="android.widget.TextView" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[504,280][576,328]" />
                </node>
                <node text="Cette année" resource-id="" class="android.widget.TextView" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[435,425][644,477]" />
              </node>
            </hierarchy>
            """
        let tree = try #require(UIAutomatorParser.parse(xml))
        // the test id is on a view that is not in the list of elements, and still names the button that has none
        #expect(!tree.elements.contains { $0.identifier == "back" })
        #expect(tree.markers.map(\.identifier) == ["back"])
        #expect(tree.target(atX: 79, y: 147).id == "back")
        // a tab described “Mois” with the text “Mois” on it is one “Mois”
        #expect(tree.target(atX: 540, y: 304).text == "Mois")
        // a list that scrolls is not what is pressed, so its text is a text on the screen
        #expect(tree.target(atX: 240, y: 604).text == "Semaine")
        // a text with nothing to press under it
        #expect(tree.target(atX: 540, y: 451).text == "Cette année")
        // and nothing at all is a point
        #expect(tree.target(atX: 900, y: 2000) == FlowTarget(x: 900.0 / 1080, y: 2000.0 / 2400))
    }

    @Test("what is on top is told by the layer of its window and the drawing order of its views, not by where it is in the list")
    func stacking() throws {
        func node(_ text: String, _ bounds: String, order: Int, clickable: Bool = true, close: Bool = true) -> String {
            "<node text=\"\(text)\" resource-id=\"\" class=\"android.widget.TextView\" package=\"com.app\" content-desc=\"\" "
                + "clickable=\"\(clickable)\" scrollable=\"false\" drawing-order=\"\(order)\" bounds=\"\(bounds)\"" + (close ? " />" : ">")
        }
        let page = "<node text=\"\" resource-id=\"\" class=\"android.widget.FrameLayout\" package=\"com.app\" content-desc=\"\" "
            + "clickable=\"false\" scrollable=\"false\" drawing-order=\"0\" bounds=\"[0,0][1080,2400]\">"
        // a menu is a window of its own, over the app's: listed first here, as a device may list it, and on top all the same
        let windows = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
            <window layer="3">\(node("Préférences", "[600,200][1000,300]", order: 1))</window>
            <window layer="1">\(page)\(node("Fournisseur Météo Marine", "[0,150][1080,350]", order: 1))</node></window>
            </hierarchy>
            """
        let tree = try #require(UIAutomatorParser.parse(windows))
        #expect(tree.size == ScreenSize(width: 1080, height: 2400))
        #expect(tree.target(atX: 800, y: 250).text == "Préférences")
        #expect(tree.target(atX: 100, y: 250).text == "Fournisseur Météo Marine")
        // a reader says how big the screen is, because the window at the bottom is not always all of it (a popup is a window)
        let sized = windows.replacingOccurrences(of: #"<hierarchy rotation="0">"#, with: #"<hierarchy rotation="0" width="1080" height="2400">"#)
            .replacingOccurrences(of: page, with: "<node text=\"\" class=\"android.widget.FrameLayout\" package=\"com.app\" clickable=\"false\" scrollable=\"false\" drawing-order=\"0\" bounds=\"[0,0][1080,1400]\">")
        #expect(try #require(UIAutomatorParser.parse(sized)).size == ScreenSize(width: 1080, height: 2400))
        // a dump with no size of its own: the screen is as big as the biggest window, not the first one listed
        #expect(tree.size == ScreenSize(width: 1080, height: 2400))
        // and the other way round in the list
        let reversed = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
            <window layer="1">\(page)\(node("Fournisseur Météo Marine", "[0,150][1080,350]", order: 1))</node></window>
            <window layer="3">\(node("Préférences", "[600,200][1000,300]", order: 1))</window>
            </hierarchy>
            """
        #expect(try #require(UIAutomatorParser.parse(reversed)).target(atX: 800, y: 250).text == "Préférences")

        // two views of one parent that overlap: the one drawn last has the greater drawing order, wherever it is in the XML
        let siblings = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
            <node text="" resource-id="" class="android.widget.FrameLayout" package="com.app" content-desc="" clickable="false" scrollable="false" drawing-order="0" bounds="[0,0][1080,2400]">
            \(node("Over", "[100,100][500,300]", order: 5))
            \(node("Under", "[100,100][500,300]", order: 1))
            </node></hierarchy>
            """
        #expect(try #require(UIAutomatorParser.parse(siblings)).target(atX: 300, y: 200).text == "Over")
        // a view in a view that is drawn over another one is over the other one's views, whatever their own order
        let nested = """
            <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
            <node text="" resource-id="" class="android.widget.FrameLayout" package="com.app" content-desc="" clickable="false" scrollable="false" drawing-order="0" bounds="[0,0][1080,2400]">
            \(node("", "[0,0][600,600]", order: 1, close: false))\(node("Behind", "[100,100][500,300]", order: 9))</node>
            \(node("", "[0,0][600,600]", order: 2, close: false))\(node("Front", "[100,100][500,300]", order: 1))</node>
            </node></hierarchy>
            """
        #expect(try #require(UIAutomatorParser.parse(nested)).target(atX: 300, y: 200).text == "Front")
    }

    @Test("a mistake can be taken back, and a new start is empty")
    func removing() {
        let clock = Clock()
        var recorder = recorder(clock)
        recorder.launch(app: "com.example")
        recorder.key(.home)
        recorder.removeLast()
        #expect(recorder.steps == [.launch(app: "com.example")])
        recorder.reset()
        #expect(recorder.steps.isEmpty)
    }
}

@Suite("Flow files")
struct FlowFileTests {
    private let flow = Flow(name: "Sign in", platform: "android", app: "com.example", steps: [
        .launch(app: "com.example"),
        .tap(FlowTarget(x: 0.5, y: 0.44, text: "Sign in", id: "com.example:id/login")),
        .tap(FlowTarget(x: 0.3, y: 0.525, text: "It's 3.50 (net)")),
        .tap(FlowTarget(x: 0.25, y: 0.6)),
        .longPress(FlowTarget(x: 0.5, y: 0.5, text: "Row")),
        .type("a@b.c"),
        .key(.enter),
        .key(.appSwitcher),
        .wait(ms: 2500),
        .swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, durationMs: 400)
    ])

    @Test("a flow is a file a person can read, and comes back as it was")
    func roundTrip() throws {
        let data = try flow.json()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""do" : "tap""#))
        #expect(text.contains(#""do" : "long_press""#))
        #expect(text.contains(#""text" : "Sign in""#))
        #expect(try Flow.from(json: data) == flow)
    }

    @Test("a step that is not known, or a key that is not, is said")
    func bad() {
        #expect(throws: DecodingError.self) { try Flow.from(json: Data(#"{"name":"x","steps":[{"do":"fly"}]}"#.utf8)) }
        #expect(throws: DecodingError.self) { try Flow.from(json: Data(#"{"name":"x","steps":[{"do":"key","key":"oops"}]}"#.utf8)) }
        #expect(throws: DecodingError.self) { try Flow.from(json: Data("not json".utf8)) }
    }

    @Test("the Maestro file starts the app and taps what was there, by id first, and escapes what Maestro reads as a pattern")
    func maestro() {
        #expect(MaestroExport.yaml(flow) == """
            # Sign in
            appId: 'com.example'
            ---
            - launchApp:
                appId: 'com.example'
            - tapOn:
                id: 'login'
            - tapOn: 'It''s 3\\.50 \\(net\\)'
            - tapOn:
                point: '25%, 60%'
            - longPressOn: 'Row'
            - inputText: 'a@b.c'
            - pressKey: Enter
            # app_switcher has no Maestro command
            - waitForAnimationToEnd:
                timeout: 2500
            - swipe:
                start: 50%, 80%
                end: 50%, 20%
                duration: 400

            """)
    }

    @Test("a flow of an app that is not launched by a step starts it first, and one with no app asks for its id")
    func maestroHeader() {
        let tapped = Flow(name: "", app: "com.example", steps: [.key(.home)])
        #expect(MaestroExport.yaml(tapped) == "appId: 'com.example'\n---\n- launchApp\n- pressKey: Home\n")
        let anonymous = Flow(name: "", steps: [.key(.back)])
        #expect(MaestroExport.yaml(anonymous) == "appId: 'com.example.app'  # the id of the app\n---\n- pressKey: Back\n")
    }

    @Test("an icon font's character is shown by its code, and other texts as they are")
    func icons() {
        #expect(FlowStep.tap(FlowTarget(x: 0, y: 0, text: "\u{F035C}")).summary == "Tap icon U+F035C")
        #expect(FlowStep.tap(FlowTarget(x: 0, y: 0, text: "\u{E900}\u{E901}")).summary == "Tap icon U+E900 U+E901")
        #expect(FlowStep.tap(FlowTarget(x: 0, y: 0, text: "Menu")).summary == "Tap “Menu”")
        #expect(FlowStep.tap(FlowTarget(x: 0, y: 0, text: "Menu \u{F035C}")).summary == "Tap “Menu \u{F035C}”")
        #expect(FlowStep.type("\u{F035C}").summary == "Type “\u{F035C}”")
    }

    @Test("the keys of the platforms are the device keys")
    func keys() {
        #expect(DeviceKey(androidCode: 4) == .back)
        #expect(DeviceKey(androidCode: 66) == .enter)
        #expect(DeviceKey(androidCode: 9999) == nil)
        #expect(DeviceKey(simulatorCode: "ArrowDown") == .down)
        #expect(DeviceKey(simulatorCode: "F5") == nil)
        #expect(DeviceKey(button: .appSwitcher) == .appSwitcher)
        #expect(DeviceKey(button: .action) == nil)
    }
}
