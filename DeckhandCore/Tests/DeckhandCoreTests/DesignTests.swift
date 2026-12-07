import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DeckhandCore

@Suite("Design colours")
struct DesignColorTests {
    @Test("a hex colour is read in each of its forms, and written back in capitals")
    func hex() throws {
        #expect(DesignColor(hex: "#336699") == DesignColor(red: 0x33, green: 0x66, blue: 0x99))
        #expect(DesignColor(hex: "336699") == DesignColor(red: 0x33, green: 0x66, blue: 0x99))
        #expect(DesignColor(hex: "#369") == DesignColor(red: 0x33, green: 0x66, blue: 0x99))
        #expect(DesignColor(hex: "#33669980")?.alpha == 0x80)
        #expect(DesignColor(hex: "not a colour") == nil)
        #expect(DesignColor(hex: "#12345") == nil)
        #expect(DesignColor(red: 0x33, green: 0x66, blue: 0x99).hex == "#336699")
        #expect(DesignColor(red: 0x0A, green: 0xBC, blue: 0xDE, alpha: 0x40).hex == "#0ABCDE40")
        #expect(DesignColor(red: 0x33, green: 0x66, blue: 0x99).rgb == "rgb(51, 102, 153)")
    }

    @Test("the hue, saturation and lightness of a colour")
    func hsl() {
        #expect(DesignColor(red: 255, green: 0, blue: 0).hsl == "hsl(0, 100%, 50%)")
        #expect(DesignColor(red: 0x33, green: 0x66, blue: 0x99).hsl == "hsl(210, 50%, 40%)")
        #expect(DesignColor(red: 255, green: 255, blue: 255).hsl == "hsl(0, 0%, 100%)")
        #expect(DesignColor(red: 0, green: 0, blue: 0).hsl == "hsl(0, 0%, 0%)")
        #expect(DesignColor(red: 0, green: 255, blue: 0).hsl == "hsl(120, 100%, 50%)")
        #expect(DesignColor(red: 0, green: 0, blue: 255).hsl == "hsl(240, 100%, 50%)")
    }

    @Test("contrast is 21 for black on white and 1 for a colour on itself, and is graded as WCAG does")
    func contrast() {
        let black = DesignColor(hex: "#000000")!, white = DesignColor(hex: "#FFFFFF")!
        #expect(abs(DesignColor.contrast(black, white) - 21) < 0.001)
        #expect(abs(DesignColor.contrast(white, black) - 21) < 0.001)
        #expect(DesignColor.contrast(white, white) == 1)
        // #767676 is the lightest grey that passes AA for text on white
        let grey = DesignColor(hex: "#767676")!
        #expect(abs(DesignColor.contrast(grey, white) - 4.54) < 0.01)
        #expect(DesignColor.grade(forContrast: 21) == .aaa)
        #expect(DesignColor.grade(forContrast: 7) == .aaa)
        #expect(DesignColor.grade(forContrast: 4.54) == .aa)
        #expect(DesignColor.grade(forContrast: 3.2) == .aaLarge)
        #expect(DesignColor.grade(forContrast: 2.9) == .fail)
    }
}

@Suite("Pixels, metrics and redlines")
struct DesignMeasureTests {
    /// A PNG of 3 × 2 pixels: red, green, blue over white, black, grey.
    private func png() throws -> Data {
        let pixels: [UInt8] = [255, 0, 0, 255,   0, 255, 0, 255,   0, 0, 255, 255,
                               255, 255, 255, 255,   0, 0, 0, 255,   128, 128, 128, 255]
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 12,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test("the colour of a pixel is the colour that was in the picture, and a point outside it is nothing")
    func pixels() throws {
        let image = try #require(PixelImage(data: try png()))
        #expect(image.width == 3 && image.height == 2)
        #expect(image.color(atX: 0, y: 0)?.hex == "#FF0000")
        #expect(image.color(atX: 1, y: 0)?.hex == "#00FF00")
        #expect(image.color(atX: 2, y: 0)?.hex == "#0000FF")
        #expect(image.color(atX: 0, y: 1)?.hex == "#FFFFFF")
        #expect(image.color(atX: 1, y: 1)?.hex == "#000000")
        #expect(image.color(atX: 2, y: 1)?.hex == "#808080")
        #expect(image.color(atX: 3, y: 0) == nil)
        #expect(image.color(atX: -1, y: 0) == nil)
        let around = image.neighbourhood(aroundX: 0, y: 0, radius: 1)
        #expect(around.count == 3 && around[0].count == 3)
        #expect(around[0][0] == nil)
        #expect(around[1][1]?.hex == "#FF0000")
        #expect(around[1][2]?.hex == "#00FF00")
        #expect(around[2][1]?.hex == "#FFFFFF")
        #expect(PixelImage(data: Data("not a picture".utf8)) == nil)
    }

    @Test("pixels are points and dp at the scale of the display, and said in both")
    func metrics() {
        let phone = DisplayMetrics(size: ScreenSize(width: 1206, height: 2622), scale: 3, unit: "pt")
        #expect(phone.points(fromPixels: 48) == 16)
        #expect(phone.points(fromPixels: 50) == 16.7)
        #expect(phone.pixels(fromPoints: 16) == 48)
        #expect(phone.describe(pixels: 48) == "48 px · 16 pt")
        #expect(phone.describe(pixels: 50) == "50 px · 16.7 pt")
        let android = DisplayMetrics(size: ScreenSize(width: 1080, height: 2400), scale: 2.625, unit: "dp")
        #expect(android.describe(pixels: 105) == "105 px · 40 dp")
        // a device that does not say is in pixels
        #expect(DisplayMetrics(size: ScreenSize(width: 10, height: 10), scale: 1, unit: "px").describe(pixels: 12) == "12 px")
        #expect(DisplayMetrics(size: ScreenSize(width: 10, height: 10), scale: 0, unit: "dp").scale == 1)
        #expect(DisplayMetrics.parseDensity("Physical density: 420\n") == 420)
        #expect(DisplayMetrics.parseDensity("Physical density: 420\nOverride density: 480\n") == 480)
        #expect(DisplayMetrics.parseDensity("nothing") == nil)
    }

    @Test("two elements side by side are marked with the gap, and one inside the other with its margins")
    func redlines() {
        typealias R = Redline.Rect
        // side by side, level: one gap across
        let apart = Redline.between(R(x: 0, y: 0, width: 100, height: 50), R(x: 130, y: 0, width: 80, height: 50))
        #expect(apart.count == 1)
        #expect(apart[0].isHorizontal && apart[0].length == 30)
        #expect(apart[0].fromX == 100 && apart[0].toX == 130 && apart[0].fromY == 25)
        // one in the other: a margin on each side, across and down
        let inside = Redline.between(R(x: 0, y: 0, width: 200, height: 100), R(x: 20, y: 10, width: 120, height: 60))
        let horizontal = inside.filter(\.isHorizontal).map(\.length).sorted()
        let vertical = inside.filter { !$0.isHorizontal }.map(\.length).sorted()
        #expect(horizontal == [20, 60])
        #expect(vertical == [10, 30])
        // the other way round says the same
        let reversed = Redline.between(R(x: 20, y: 10, width: 120, height: 60), R(x: 0, y: 0, width: 200, height: 100))
        #expect(reversed.map(\.length).sorted() == inside.map(\.length).sorted())
        // one above the other, not overlapping across: the gap down, and none across
        let stacked = Redline.between(R(x: 0, y: 0, width: 100, height: 40), R(x: 150, y: 90, width: 100, height: 40))
        #expect(stacked.contains { $0.isHorizontal && $0.length == 50 })
        #expect(stacked.contains { !$0.isHorizontal && $0.length == 50 })
        // touching or the same: nothing to mark
        #expect(Redline.between(R(x: 0, y: 0, width: 10, height: 10), R(x: 0, y: 0, width: 10, height: 10)).isEmpty)
        #expect(Redline.between(R(x: 0, y: 0, width: 10, height: 10), R(x: 10, y: 0, width: 10, height: 10)).isEmpty)
    }
}

@Suite("Design settings")
struct DesignSettingsTests {
    @Test("an image goes on the screen as it is asked: all of it, as wide as the screen, or pixel for pixel, and then moved and scaled")
    func layout() {
        var overlay = DesignSettings.Overlay(path: "/mock.png")
        // a mock-up of 1080 × 1000 on a screen of 1080 × 2400
        overlay.fit = .width
        var frame = OverlayLayout.frame(of: overlay, imageWidth: 540, imageHeight: 1200, screenWidth: 1080, screenHeight: 2400)
        #expect(frame.x == 0 && frame.y == 0 && frame.width == 1080 && frame.height == 2400)
        overlay.fit = .screen
        frame = OverlayLayout.frame(of: overlay, imageWidth: 1000, imageHeight: 1000, screenWidth: 1080, screenHeight: 2400)
        #expect(frame.width == 1080 && frame.height == 1080 && frame.x == 0 && frame.y == 660)
        overlay.fit = .actual
        frame = OverlayLayout.frame(of: overlay, imageWidth: 400, imageHeight: 300, screenWidth: 1080, screenHeight: 2400)
        #expect(frame.width == 400 && frame.height == 300 && frame.x == 0 && frame.y == 0)
        overlay.offsetX = 12
        overlay.offsetY = -4
        overlay.scale = 2
        frame = OverlayLayout.frame(of: overlay, imageWidth: 400, imageHeight: 300, screenWidth: 1080, screenHeight: 2400)
        #expect(frame.x == 12 && frame.y == -4 && frame.width == 800 && frame.height == 600)
        // nothing to lay out gives nothing
        #expect(OverlayLayout.frame(of: overlay, imageWidth: 0, imageHeight: 10, screenWidth: 10, screenHeight: 10).width == 0)
    }

    @Test("settings kept by an earlier version, which had no inset guides, are still read")
    func olderSettings() throws {
        let old = Data(#"{"A":{"grid":{"isVisible":true,"spacing":4,"margin":16,"showsCenter":false},"overlay":{"path":"/m.png","opacity":0.5,"fit":"width","offsetX":0,"offsetY":0,"scale":1,"difference":false,"isVisible":true}}}"#.utf8)
        let decoded = try JSONDecoder().decode([String: DesignSettings].self, from: old)
        #expect(decoded["A"]?.showsInsets == false)
        #expect(decoded["A"]?.grid.spacing == 4)
        #expect(decoded["A"]?.overlay?.path == "/m.png")
        // and with it on, it is kept
        var settings = DesignSettings()
        settings.showsInsets = true
        let again = try JSONDecoder().decode(DesignSettings.self, from: try JSONEncoder().encode(settings))
        #expect(again.showsInsets)
        #expect(!settings.isDefault)
    }

    @Test("the settings of a device are kept, are the defaults for one that has none, and a device back at the defaults is forgotten")
    func store() throws {
        let suite = "dh-design-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DesignStore(defaults: defaults)
        #expect(store.settings(for: "A").isDefault)
        var settings = DesignSettings()
        settings.overlay = DesignSettings.Overlay(path: "/mock.png")
        settings.overlay?.opacity = 0.3
        settings.overlay?.difference = true
        settings.grid.isVisible = true
        settings.grid.spacing = 4
        store.set(settings, for: "A")
        // another instance reads the same
        let again = DesignStore(defaults: defaults).settings(for: "A")
        #expect(again == settings)
        #expect(again.overlay?.opacity == 0.3)
        #expect(store.settings(for: "B").isDefault)
        store.set(DesignSettings(), for: "A")
        #expect(defaults.data(forKey: "designSettings").flatMap { try? JSONDecoder().decode([String: DesignSettings].self, from: $0) }?.isEmpty == true)
    }
}


@Suite("Insets")
struct DeviceInsetsTests {
    /// Lines of `dumpsys window displays` of an emulator of Android 17 (1080 × 2400): a gesture navigation bar, no cutout.
    private let emulator = """
          mDisplayCutout=DisplayCutout{insets=Rect(0, 0 - 0, 0) waterfall=Insets{left=0, top=0, right=0, bottom=0} boundingRect={Bounds=[Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0)]} cutoutPath=null}
            InsetsSource id=3 type=ime frame=[0,0][0,0] visibleFrame=[0,2274][1080,2400] visible=false flags=INVALID sideHint=NONE
            InsetsSource id=1a9e0001 type=navigationBars frame=[0,2337][1080,2400] visible=true flags=SUPPRESS_SCRIM|ANIMATE_RESIZING sideHint=BOTTOM
            InsetsSource id=1a9e0004 type=systemGestures frame=[0,0][78,2400] visible=true flags= sideHint=LEFT
            InsetsSource id=69080000 type=statusBars frame=[0,0][1080,63] visible=true flags= sideHint=TOP
            InsetsSource id=69080006 type=tappableElement frame=[0,0][1080,63] visible=true flags= sideHint=TOP
        """

    /// And of a phone of Android 16 (824 × 1648) with a camera hole at the top, listed after a display that has none.
    private let phone = """
          mDisplayCutout=DisplayCutout{insets=Rect(0, 0 - 0, 0) waterfall=Insets{left=0, top=0, right=0, bottom=0} boundingRect={Bounds=[Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0)]} cutoutPath=null}
          mDisplayCutout=DisplayCutout{insets=Rect(0, 49 - 0, 0) waterfall=Insets{left=0, top=0, right=0, bottom=0} boundingRect={Bounds=[Rect(0, 0 - 0, 0), Rect(375, 0 - 450, 49), Rect(0, 0 - 0, 0), Rect(0, 0 - 0, 0)]} cutoutPath=Path}
            InsetsSource id=3 type=ime frame=[0,0][0,0] visibleFrame=[0,999][824,1648] visible=false flags=INVALID sideHint=NONE boundingRects=null
            InsetsSource id=27 type=displayCutout frame=[0,0][824,49] visible=true flags= sideHint=TOP boundingRects=null
            InsetsSource id=36d40000 type=statusBars frame=[0,0][824,53] visible=true flags= sideHint=TOP boundingRects=null
            InsetsSource id=41000001 type=navigationBars frame=[0,1558][824,1648] visible=true flags= sideHint=BOTTOM boundingRects=null
        """

    @Test("the bars of an Android device are its status bar and its navigation bar, with their frames, and the safe area is what is left")
    func androidBars() throws {
        let insets = try #require(AndroidInsets.parse(emulator, width: 1080, height: 2400))
        #expect(insets.bars.map(\.name) == ["Navigation bar", "Status bar"])
        #expect(insets.bars.first { $0.name == "Status bar" }?.rect == Redline.Rect(x: 0, y: 0, width: 1080, height: 63))
        #expect(insets.bars.first { $0.name == "Navigation bar" }?.rect == Redline.Rect(x: 0, y: 2337, width: 1080, height: 63))
        #expect(insets.cutouts.isEmpty)
        // a keyboard that is not up is not there, and the gesture edges are not bars
        #expect(!insets.bars.contains { $0.name == "Keyboard" })
        let safe = insets.safe
        #expect(safe.top == 63 && safe.bottom == 63 && safe.left == 0 && safe.right == 0)
        #expect(insets.safeArea == Redline.Rect(x: 0, y: 63, width: 1080, height: 2274))
        #expect(insets.source == "what the device says")
    }

    @Test("the camera hole of a phone is a cutout, found even when another display lists none, and content stays below it")
    func androidCutout() throws {
        let insets = try #require(AndroidInsets.parse(phone, width: 824, height: 1648))
        #expect(insets.cutouts == [.init(name: "Display cutout", rect: Redline.Rect(x: 375, y: 0, width: 75, height: 49))])
        // the status bar is taller than the hole: 53 px
        #expect(insets.safe.top == 53)
        #expect(insets.safe.bottom == 90)
    }

    @Test("a keyboard that is up is a bar of the screen, but not part of what is safe")
    func keyboard() throws {
        let up = emulator.replacingOccurrences(of: "visibleFrame=[0,2274][1080,2400] visible=false", with: "visibleFrame=[0,1500][1080,2400] visible=true")
        let insets = try #require(AndroidInsets.parse(up, width: 1080, height: 2400))
        #expect(insets.bars.first { $0.name == "Keyboard" }?.rect == Redline.Rect(x: 0, y: 1500, width: 1080, height: 900))
        #expect(insets.safe.bottom == 63)
    }

    @Test("a navigation bar at the side, as on a phone turned with three buttons, is an inset of that side")
    func sideBar() throws {
        let landscape = """
            InsetsSource id=1 type=navigationBars frame=[2337,0][2400,1080] visible=true flags= sideHint=RIGHT
            InsetsSource id=2 type=statusBars frame=[0,0][2400,63] visible=true flags= sideHint=TOP
            """
        let insets = try #require(AndroidInsets.parse(landscape, width: 2400, height: 1080))
        let safe = insets.safe
        #expect(safe.right == 63 && safe.top == 63 && safe.left == 0 && safe.bottom == 0)
    }

    @Test("an Android that says nothing of insets has none")
    func nothing() {
        #expect(AndroidInsets.parse("no insets here", width: 1080, height: 2400) == nil)
        #expect(AndroidInsets.parse("", width: 1080, height: 2400) == nil)
    }

    @Test("an iPhone with a Dynamic Island: the status bar, the island and the home indicator upright, and the sides when turned")
    func iPhone() throws {
        // an iPhone 17 Pro: 402 × 874 points at three pixels to the point
        let portrait = try #require(IOSInsets.insets(pointWidth: 402, pointHeight: 874, scale: 3, landscape: false))
        #expect(portrait.width == 1206 && portrait.height == 2622)
        #expect(portrait.bars.first { $0.name == "Status bar" }?.rect == Redline.Rect(x: 0, y: 0, width: 1206, height: 186))
        #expect(portrait.bars.first { $0.name == "Home indicator" }?.rect == Redline.Rect(x: 0, y: 2520, width: 1206, height: 102))
        let island = try #require(portrait.cutouts.first)
        #expect(island.name == "Dynamic Island")
        #expect(island.rect == Redline.Rect(x: 414, y: 42, width: 378, height: 111))
        #expect(portrait.safe.top == 186 && portrait.safe.bottom == 102)
        #expect(portrait.source.contains("iPhone"))
        // on its side: no status bar, the island's side is kept at both ends, the indicator is thinner
        let landscape = try #require(IOSInsets.insets(pointWidth: 874, pointHeight: 402, scale: 3, landscape: true))
        #expect(landscape.width == 2622 && landscape.height == 1206)
        #expect(landscape.bars.filter { $0.name == "Cutout side" }.count == 2)
        #expect(landscape.safe.left == 186 && landscape.safe.right == 186 && landscape.safe.top == 0 && landscape.safe.bottom == 63)
        #expect(landscape.cutouts.first?.rect == Redline.Rect(x: 42, y: 414, width: 111, height: 378))
    }

    @Test("an older iPhone has a status bar of 20 points and no home indicator, a notch is a notch, and a size that is not known has none")
    func olderPhones() throws {
        let se = try #require(IOSInsets.insets(pointWidth: 375, pointHeight: 667, scale: 2, landscape: false))
        #expect(se.bars.map(\.name) == ["Status bar"])
        #expect(se.safe.top == 40 && se.safe.bottom == 0)
        #expect(se.cutouts.isEmpty)
        let x = try #require(IOSInsets.insets(pointWidth: 375, pointHeight: 812, scale: 3, landscape: false))
        #expect(x.cutouts.first?.name == "Notch")
        #expect(x.safe.top == 132)
        #expect(IOSInsets.insets(pointWidth: 123, pointHeight: 456, scale: 2, landscape: false) == nil)
        // an iPad has the same bars whichever way it is held
        let ipad = try #require(IOSInsets.insets(pointWidth: 834, pointHeight: 1194, scale: 2, landscape: false))
        #expect(ipad.bars.map(\.name) == ["Status bar", "Home indicator"])
        #expect(ipad.safe.top == 48 && ipad.safe.bottom == 40)
    }
}
