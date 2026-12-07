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
