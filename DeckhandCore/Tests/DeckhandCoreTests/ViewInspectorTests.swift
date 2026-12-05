import Foundation
import Testing
@testable import DeckhandCore

/// Two activities of two tasks, the first stopped and the second in front: what `dumpsys activity top` gives.
private let twoActivities = """
    TASK 10181:app.example id=386 userId=0
      ACTIVITY app.example/.ui.MainActivity 49113bc pid=24539
        Local Activity 2b24d82 State:
          mResumed=false mStopped=true mFinished=false
        View Hierarchy:
          DecorView@cec1253[MainActivity]
            android.widget.LinearLayout{58484f7 V.E...... .......D 0,0-1860,2480}
              android.widget.TextView{7af31c2 V.ED..... ......ID 0,0-100,50 #7f0800aa app:id/stale}
        Looper (main, tid 2) {942a80e}
    TASK 10123:org.koreader.launcher id=396 userId=0
      ACTIVITY org.koreader.launcher/.MainActivity 43d3423 pid=26262
        Local Activity 3166445 State:
          mResumed=true mStopped=false mFinished=false
        View Hierarchy:
          DecorView@40d339f[MainActivity]
            android.widget.LinearLayout{ae56b4a V.E...... ......ID 0,0-1860,2480}
              android.view.ViewStub{649e638 G.E...... ......I. 0,0-0,0 #10201b3 android:id/action_mode_bar_stub}
              android.widget.FrameLayout{6f1e8b5 V.E...... ......ID 0,0-1860,2480 #1020002 android:id/content}
                android.widget.LinearLayout{1a2b3c4 V.E...... ......ID 100,200-900,1200}
                  android.widget.Button{5d6e7f8 VFED..C.. .F....ID 10,20-410,120 #7f080010 app:id/login}
                  android.widget.TextView{9a8b7c6 G.ED..... ......ID 10,150-410,200 #7f080011 app:id/hidden}
                    android.view.View{0d1e2f3 V.ED..... ......ID 0,0-50,50}
            android.view.View{3f6f93e I.ED..... ......ID 0,2480-1860,2480 #1020030 android:id/navigationBarBackground}
        Looper (main, tid 2) {8ec4611}
          (Total messages: 0, polling=false, quitting=false)
    """

@Suite("Android view dump")
struct AndroidViewDumpTests {
    @Test("the activity that is resumed is the one shown, and its package says which app")
    func resumed() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        #expect(tree.app == "org.koreader.launcher")
        #expect(tree.source == .viewHierarchy)
        #expect(tree.flattened.contains { $0.identifier == "app:id/stale" } == false)
        #expect(tree.roots.count == 1)
        #expect(tree.roots[0].className == "DecorView")
        #expect(tree.roots[0].label == "MainActivity")
        #expect((tree.roots[0].width, tree.roots[0].height) == (1860, 2480))
    }

    @Test("views nest as their indent says, and ids are their place in the tree")
    func nesting() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        let decor = tree.roots[0]
        #expect(decor.shortName == "DecorView")
        #expect(decor.id == "0")
        #expect(decor.children.map(\.shortName) == ["LinearLayout", "View"])
        #expect(decor.children[0].id == "0.0")
        #expect(decor.children[0].children.map(\.shortName) == ["ViewStub", "FrameLayout"])
        let button = try #require(tree.flattened.first { $0.identifier == "app:id/login" })
        #expect(button.className == "android.widget.Button")
        #expect(tree.node(id: button.id) == button)
        #expect(tree.path(to: button.id).map(\.shortName) == ["DecorView", "LinearLayout", "FrameLayout", "LinearLayout", "Button"])
    }

    @Test("a position is the parent's added to the view's own")
    func positions() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        let button = try #require(tree.flattened.first { $0.identifier == "app:id/login" })
        #expect((button.x, button.y, button.width, button.height) == (110, 220, 400, 100))
        #expect((button.centerX, button.centerY) == (310, 270))
    }

    @Test("flags become what a view is: clickable, focusable, enabled, visible")
    func flags() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        let button = try #require(tree.flattened.first { $0.identifier == "app:id/login" })
        #expect(button.traits.contains("clickable"))
        #expect(button.traits.contains("focusable"))
        #expect(button.traits.contains("focused"))
        #expect(button.enabled)
        #expect(button.visibility == .visible)
    }

    @Test("gone and invisible views are told apart, and what is inside them is not shown")
    func visibility() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        let gone = try #require(tree.flattened.first { $0.identifier == "app:id/hidden" })
        #expect(gone.visibility == .gone)
        #expect(!gone.isShown)
        #expect(gone.children.first?.visibility == .visible)
        #expect(gone.children.first?.isShown == false)
        let bar = try #require(tree.flattened.first { $0.identifier == "android:id/navigationBarBackground" })
        #expect(bar.visibility == .invisible)
    }

    @Test("a touch reaches the innermost view that is shown, and later views cover earlier ones")
    func hitTesting() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivities))
        #expect(tree.hit(x: 300, y: 250)?.identifier == "app:id/login")
        // inside the hidden text view's bounds, so the container is what is there
        #expect(tree.hit(x: 300, y: 330)?.className == "android.widget.LinearLayout")
        #expect(tree.hit(x: 5000, y: 5000) == nil)
        #expect(tree.hit(x: 50, y: 50)?.identifier == "android:id/content")
    }

    @Test("a dump without a view hierarchy is not a tree")
    func nothing() {
        #expect(AndroidViewDumpParser.parse("TASK 1\n  ACTIVITY a/.B 1 pid=2\n    mResumed=true\n") == nil)
        #expect(AndroidViewDumpParser.parse("") == nil)
    }
}

@Suite("iOS accessibility tree")
struct IOSViewTreeTests {
    @Test("containers stay, frames are pixels, and ids are paths")
    func nested() throws {
        let json = """
            {"role":"AXApplication","label":"Docs","frame":{"x":0,"y":0,"width":402,"height":874},
             "screen":{"width":402,"height":874,"target":{"pixelSize":{"width":1206,"height":2622}}},
             "children":[
               {"role":"AXGroup","label":null,"frame":{"x":0,"y":62,"width":402,"height":54},"children":[
                 {"role":"AXButton","label":"Plus","identifier":"add","frame":{"x":344,"y":66,"width":38,"height":36},"children":[]}]},
               {"role":"AXGroup","label":"gone","hidden":true,"frame":{"x":0,"y":0,"width":10,"height":10},"children":[
                 {"role":"AXButton","label":"inside","frame":{"x":0,"y":0,"width":5,"height":5},"children":[]}]}]}
            """
        let tree = try #require(BaguetteTreeParser.parseTree(json))
        #expect(tree.source == .accessibility)
        #expect(tree.app == "Docs")
        #expect(tree.size == ScreenSize(width: 1206, height: 2622))
        #expect(tree.count == 5)
        let plus = try #require(tree.node(id: "0.0.0"))
        #expect(plus.className == "Button")
        #expect(plus.identifier == "add")
        #expect((plus.x, plus.y, plus.width, plus.height) == (1032, 198, 114, 108))
        #expect(tree.hit(x: 1080, y: 250)?.id == "0.0.0")
        #expect(tree.node(id: "0.1.0")?.isShown == false)
        #expect(tree.hit(x: 3, y: 3)?.id != "0.1.0")
    }
}

private func device(_ id: String, state: DeviceState = .running) -> Device {
    Device(id: id, name: id, platform: .android, osVersion: "API 35", state: state, serial: "emulator-\(id)")
}

private func tree(_ nodes: ViewNode...) -> ViewTree {
    ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: nodes)
}

private func view(_ id: String, _ name: String = "android.view.View", label: String? = nil, x: Int = 0, y: Int = 0,
                  children: [ViewNode] = []) -> ViewNode {
    ViewNode(id: id, className: name, label: label, x: x, y: y, width: 50, height: 50, children: children)
}

private final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<ViewTree, ShellError>]
    private(set) var reads: [String] = []
    init(_ results: [Result<ViewTree, ShellError>]) { self.results = results }

    func next(_ device: Device) throws -> ViewTree {
        try lock.withLock {
            reads.append(device.id)
            let result = results.count > 1 ? results.removeFirst() : results[0]
            return try result.get()
        }
    }

    var count: Int { lock.withLock { reads.count } }
}

@MainActor
@Suite("View inspector")
struct ViewInspectorViewModelTests {
    private func wait(for condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("following a device reads it, and the tree stays up to date while live")
    func live() async {
        let script = Script([.success(tree(view("0", label: "one"))), .success(tree(view("0", label: "two")))])
        let model = ViewInspectorViewModel(interval: .milliseconds(20)) { try script.next($0) }
        model.follow(device("a"))
        await wait { model.tree?.roots.first?.label == "two" }
        #expect(model.tree?.roots.first?.label == "two")
        #expect(script.count >= 2)
        model.stop()
    }

    @Test("not live reads once, and refresh reads again")
    func notLive() async {
        let script = Script([.success(tree(view("0")))])
        let model = ViewInspectorViewModel(interval: .milliseconds(10)) { try script.next($0) }
        model.isLive = false
        model.follow(device("a"))
        await wait { model.tree != nil }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(script.count == 1)
        await model.refresh()
        #expect(script.count == 2)
        model.stop()
    }

    @Test("a device that is not running is not read, and a new device starts from nothing")
    func devices() async {
        let script = Script([.success(tree(view("0")))])
        let model = ViewInspectorViewModel(interval: .milliseconds(10)) { try script.next($0) }
        model.follow(device("a", state: .stopped))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(script.count == 0)
        model.follow(device("a"))
        await wait { model.tree != nil }
        model.selectedId = "0"
        model.follow(device("b"))
        #expect(model.tree == nil)
        #expect(model.selectedId == nil)
        model.stop()
    }

    @Test("a failure is said, and the last tree stays until a read works")
    func failure() async {
        let script = Script([.success(tree(view("0"))), .failure(ShellError(command: "dumpsys", exitCode: 1, stderr: "busy")),
                             .success(tree(view("0", label: "back")))])
        let model = ViewInspectorViewModel(interval: .milliseconds(20)) { try script.next($0) }
        model.follow(device("a"))
        await wait { model.error != nil }
        #expect(model.error == "busy")
        #expect(model.tree != nil)
        await wait { model.error == nil && model.tree?.roots.first?.label == "back" }
        #expect(model.error == nil)
        model.stop()
    }

    @Test("a selection follows its view when the tree changes shape")
    func selection() async {
        let script = Script([
            .success(tree(view("0", children: [view("0.0", "a.Header"), view("0.1", "a.Button", label: "OK", x: 10)]))),
            .success(tree(view("0", children: [view("0.0", "a.Banner"), view("0.1", "a.Header"), view("0.2", "a.Button", label: "OK", x: 12)])))
        ])
        let model = ViewInspectorViewModel(interval: .milliseconds(15)) { try script.next($0) }
        model.isLive = false
        model.follow(device("a"))
        await wait { model.tree != nil }
        model.selectedId = "0.1"
        await model.refresh()
        #expect(model.selectedId == "0.2")
        #expect(model.selected?.label == "OK")
        model.stop()
    }

    @Test("a click on the picture picks the view under it")
    func picking() async {
        let script = Script([.success(tree(view("0", children: [view("0.0", "a.Button", x: 10)])))])
        let model = ViewInspectorViewModel { try script.next($0) }
        model.isLive = false
        model.follow(device("a"))
        await wait { model.tree != nil }
        model.select(atX: 20, y: 20)
        #expect(model.selectedId == "0.0")
        model.hover(atX: 1, y: 1)
        #expect(model.hoveredId == "0")
        model.select(atX: 900, y: 900)
        #expect(model.selectedId == nil)
        model.stop()
    }
}

@Suite("Picking views")
struct PickingTests {
    /// A window with a page that draws, a button on it, and an empty container laid over all of it.
    private let tree = ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: [
        ViewNode(id: "0", className: "UIWindow", x: 0, y: 0, width: 100, height: 100, children: [
            ViewNode(id: "0.0", className: "Page", x: 0, y: 0, width: 100, height: 100, children: [
                ViewNode(id: "0.0.0", className: "Button", x: 10, y: 10, width: 30, height: 30)]),
            ViewNode(id: "0.1", className: "PassthroughView", x: 0, y: 0, width: 100, height: 100, children: [
                ViewNode(id: "0.1.0", className: "Empty", x: 0, y: 0, width: 50, height: 50, draws: false)], draws: false)
        ], draws: false)
    ])

    @Test("the top of the stack is a container that draws nothing, so the view under it is the hit")
    func hit() {
        #expect(tree.hitStack(x: 20, y: 20).map { $0.id } == ["0.1.0", "0.1", "0.0.0", "0.0", "0"])
        #expect(tree.hit(x: 20, y: 20)?.id == "0.0.0")
        #expect(tree.hit(x: 80, y: 80)?.id == "0.0")
    }

    @Test("a big view that draws is under the small one that is on it, so the small one is picked first")
    func smallestFirst() {
        // an overlay as big as the screen that draws (a SwiftUI page), laid over a label
        let overlaid = ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: [
            ViewNode(id: "0", className: "Window", x: 0, y: 0, width: 100, height: 100, children: [
                ViewNode(id: "0.0", className: "Label", x: 10, y: 10, width: 20, height: 10),
                ViewNode(id: "0.1", className: "BigOverlay", x: 0, y: 0, width: 100, height: 100)], draws: false)])
        #expect(overlaid.pickStack(x: 15, y: 12).map { $0.id } == ["0.0", "0.1"])
        #expect(overlaid.hit(x: 15, y: 12)?.id == "0.0")
    }

    @Test("when nothing draws, the top view is the hit")
    func nothingDraws() {
        let bare = ViewTree(size: ScreenSize(width: 10, height: 10), source: .viewHierarchy, roots: [
            ViewNode(id: "0", className: "A", x: 0, y: 0, width: 10, height: 10, children: [
                ViewNode(id: "0.0", className: "B", x: 0, y: 0, width: 5, height: 5, draws: false)], draws: false)])
        #expect(bare.hit(x: 1, y: 1)?.id == "0.0")
    }

    @Test("a view outside a parent that clips is not there")
    func clipping() {
        let clipped = ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: [
            ViewNode(id: "0", className: "Parent", x: 0, y: 0, width: 20, height: 20, traits: ["clips"], children: [
                ViewNode(id: "0.0", className: "Child", x: 0, y: 0, width: 80, height: 80)])])
        #expect(clipped.hitStack(x: 10, y: 10).map { $0.id } == ["0.0", "0"])
        #expect(clipped.hitStack(x: 60, y: 60).isEmpty)
        #expect(clipped.hit(x: 60, y: 60) == nil)
    }

    @Test("Android's draw flag says whether a view draws")
    func androidFlag() throws {
        let tree = try #require(AndroidViewDumpParser.parse(twoActivitiesForPicking))
        #expect(tree.flattened.first { $0.identifier == "app:id/login" }?.draws == true)
        #expect(tree.flattened.first { $0.identifier == "android:id/content" }?.draws == false)
    }
}

private let twoActivitiesForPicking = """
    TASK 1:app.example id=1 userId=0
      ACTIVITY app.example/.Main 1 pid=2
        mResumed=true
        View Hierarchy:
          DecorView@1[Main]
            android.widget.FrameLayout{1 V.E...... ......ID 0,0-1080,2400 #1020002 android:id/content}
              android.widget.Button{2 VFED..C.. ......ID 100,200-500,300 #7f08 app:id/login}
        Looper (main, tid 2) {1}
    """


@Suite("Accessibility audit")
struct AccessibilityAuditTests {
    private func button(_ id: String, label: String? = nil, size: Int = 144, traits: [String] = ["clickable"], shown: Bool = true,
                        children: [ViewNode] = []) -> ViewNode {
        ViewNode(id: id, className: "UIButton", label: label, x: 0, y: 0, width: size, height: size, isShown: shown, traits: traits,
                 children: children, ref: "0x" + id)
    }

    private func tree(_ nodes: ViewNode..., scale: Double? = 3) -> ViewTree {
        ViewTree(size: ScreenSize(width: 1000, height: 1000), source: .viewHierarchy,
                 roots: [ViewNode(id: "0", className: "UIWindow", x: 0, y: 0, width: 1000, height: 1000, children: nodes, ref: "0x0")],
                 scale: scale)
    }

    @Test("a control with no label and no text in it is an error; one with a label is not")
    func missingLabel() {
        let issues = AccessibilityAudit.run(tree(button("0.0"), button("0.1", label: "Save")), platform: .ios)
        #expect(issues.map(\.nodeId) == ["0.0"])
        #expect(issues[0].rule == .missingLabel)
        #expect(issues[0].severity == .error)
    }

    @Test("a control inside an unlabelled control is not a second finding")
    func nestedUnlabelled() {
        let outer = button("0.0", children: [button("0.0.0"), button("0.0.1", label: "Inner")])
        let issues = AccessibilityAudit.run(tree(outer), platform: .ios)
        // the outer one has a labelled control inside it, so it is named, and the unlabelled sibling is its own finding
        #expect(issues.map(\.nodeId) == ["0.0.0"])
        let bare = button("0.1", children: [button("0.1.0")])
        #expect(AccessibilityAudit.run(tree(bare), platform: .ios).map(\.nodeId) == ["0.1"])
    }

    @Test("a row is labelled by the text in it, as a screen reader reads it")
    func labelInside() {
        let row = button("0.0", children: [ViewNode(id: "0.0.0", className: "UILabel", label: "Inbox", x: 0, y: 0, width: 50, height: 20)])
        #expect(AccessibilityAudit.run(tree(row), platform: .ios).isEmpty)
        let hiddenText = button("0.0", children: [ViewNode(id: "0.0.0", className: "UILabel", label: "Inbox", x: 0, y: 0, width: 50, height: 20,
                                                           visibility: .gone, isShown: false)])
        #expect(AccessibilityAudit.run(tree(hiddenText), platform: .ios).map(\.rule) == [.missingLabel])
    }

    @Test("size is asked in points on iOS and dp on Android, from the scale")
    func targetSize() {
        // 100 px at 3 px a point is 33 pt: under 44, over half of it
        let small = AccessibilityAudit.run(tree(button("0.0", label: "A", size: 100)), platform: .ios)
        #expect(small.map(\.rule) == [.smallTarget])
        #expect(small[0].severity == .warning)
        #expect(small[0].message.contains("33.3 × 33.3 pt"))
        // 100 px at 2.625 px a dp is 38 dp: under 48
        let android = AccessibilityAudit.run(tree(button("0.0", label: "A", size: 100), scale: 2.625), platform: .android)
        #expect(android[0].message.contains("38.1 × 38.1 dp"))
        // 60 px at 3 is 20 pt: under half of 44
        #expect(AccessibilityAudit.run(tree(button("0.0", label: "A", size: 60)), platform: .ios)[0].severity == .error)
        #expect(AccessibilityAudit.run(tree(button("0.0", label: "A", size: 132)), platform: .ios).isEmpty)
        // 132 px is 44 pt on iOS and 50 dp at 2.625: both big enough
        #expect(AccessibilityAudit.run(tree(button("0.0", label: "A", size: 132), scale: 2.625), platform: .android).isEmpty)
    }

    @Test("without a scale nothing is said about size, and views that are not shown or not touched are left alone")
    func leftAlone() {
        #expect(AccessibilityAudit.run(tree(button("0.0", label: "A", size: 10), scale: nil), platform: .ios).isEmpty)
        #expect(AccessibilityAudit.run(tree(button("0.0", shown: false)), platform: .ios).isEmpty)
        #expect(AccessibilityAudit.run(tree(button("0.0", traits: [])), platform: .ios).isEmpty)
        #expect(AccessibilityAudit.run(tree(button("0.0", size: 2)), platform: .ios).isEmpty)
    }

    @Test("a tree from a device dump has no text, so no label is missing from it")
    func dumpHasNoText() {
        var dump = tree(button("0.0", size: 100))
        dump.roots[0].ref = nil
        dump.roots[0].children[0].ref = nil
        let issues = AccessibilityAudit.run(dump, platform: .android)
        #expect(issues.map(\.rule) == [.smallTarget])
    }

    @Test("Android's density is read from wm density, an override first")
    func density() {
        #expect(DeviceScreen.density(in: "Physical density: 420\n") == 420)
        #expect(DeviceScreen.density(in: "Physical density: 420\nOverride density: 480\n") == 480)
        #expect(DeviceScreen.density(in: "nope") == nil)
    }

    @Test("the inspector gives the scale of the screen: an iOS scale, or an Android density")
    func scaleOfTrees() throws {
        let ios: JSONValue = ["screen": ["w": 100, "h": 200, "scale": 3], "windows": [
            ["ref": "0x1", "class": "UIWindow", "frame": [0, 0, 100, 200], "traits": ["clickable"], "children": []]]]
        #expect(InspectorTreeParser.parse(ios, app: nil)?.scale == 3)
        let android: JSONValue = ["screen": ["w": 1080, "h": 2400, "scale": 1, "density": 2.625], "windows": [
            ["ref": "0x1", "class": "DecorView", "frame": [0, 0, 1080, 2400], "visibility": "visible", "children": []]]]
        let tree = try #require(InspectorTreeParser.parse(android, app: nil))
        #expect(tree.scale == 2.625)
        #expect(tree.size == ScreenSize(width: 1080, height: 2400))
        #expect(try #require(InspectorTreeParser.parse(ios, app: nil)).roots[0].isInteractive)
    }
}
