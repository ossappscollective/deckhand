import Foundation

/// The parts of the screen that the system keeps for itself, and so what an app's own content has to stay out of: the status bar,
/// the navigation bar or home indicator, a notch or an island, the keyboard. Everything in pixels of the screen as it is turned now.
public struct DeviceInsets: Equatable, Sendable {
    public struct Bar: Equatable, Sendable {
        public var name: String
        public var rect: Redline.Rect

        public init(name: String, rect: Redline.Rect) {
            self.name = name
            self.rect = rect
        }
    }

    public var width: Double
    public var height: Double
    /// Bars the system draws, over the edge of the screen.
    public var bars: [Bar]
    /// The holes in the screen: a camera, an island, a notch.
    public var cutouts: [Bar]
    /// Where it comes from: what the device said, or the known sizes of a model.
    public var source: String

    public init(width: Double, height: Double, bars: [Bar] = [], cutouts: [Bar] = [], source: String) {
        self.width = width
        self.height = height
        self.bars = bars
        self.cutouts = cutouts
        self.source = source
    }

    /// The distances from the edges that content is safe from: the bars and the cutouts, whichever reaches further.
    public var safe: (top: Double, left: Double, bottom: Double, right: Double) {
        var inset = (top: 0.0, left: 0.0, bottom: 0.0, right: 0.0)
        for bar in bars + cutouts where bar.name != "Keyboard" {
            let r = bar.rect
            // a bar belongs to the edge it lies along
            if r.width >= width * 0.9 {
                if r.y <= 1 { inset.top = max(inset.top, r.y + r.height) }
                if r.y + r.height >= height - 1 { inset.bottom = max(inset.bottom, height - r.y) }
            } else if r.height >= height * 0.9 {
                if r.x <= 1 { inset.left = max(inset.left, r.x + r.width) }
                if r.x + r.width >= width - 1 { inset.right = max(inset.right, width - r.x) }
            } else if r.y <= 1 {
                // a cutout in the top edge, which the content stays below
                inset.top = max(inset.top, r.y + r.height)
            }
        }
        return inset
    }

    /// The rectangle of the screen that is left.
    public var safeArea: Redline.Rect {
        let s = safe
        return Redline.Rect(x: s.left, y: s.top, width: max(width - s.left - s.right, 0), height: max(height - s.top - s.bottom, 0))
    }
}

// MARK: Android

public enum AndroidInsets {
    /// What `dumpsys window displays` says of the insets: `InsetsSource id=… type=statusBars frame=[0,0][1080,63] visible=true … sideHint=TOP`
    /// for each bar, and `mDisplayCutout=DisplayCutout{… boundingRect={Bounds=[left, top, right, bottom]}}` for the holes. The
    /// frames are of the screen as it is turned. Nil where the device says nothing of them (an Android before 11).
    public static func parse(_ dump: String, width: Int, height: Int) -> DeviceInsets? {
        var bars: [DeviceInsets.Bar] = []
        var seen: Set<String> = []
        func rect(_ match: (Substring, Substring, Substring, Substring)) -> Redline.Rect? {
            guard let x1 = Double(match.0), let y1 = Double(match.1), let x2 = Double(match.2), let y2 = Double(match.3),
                  x2 > x1, y2 > y1 else { return nil }
            return Redline.Rect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
        }
        let names = ["statusBars": "Status bar", "navigationBars": "Navigation bar", "ime": "Keyboard"]
        for line in dump.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /InsetsSource id=\S+ type=(\w+) frame=\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\] (?:visibleFrame=\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\] )?visible=(true|false)/),
                  let name = names[String(match.1)], !seen.contains(name) else { continue }
            let visible = match.10 == "true"
            // the keyboard has no frame of its own: where it is when it is up is its visible frame
            let frame: Redline.Rect?
            if match.1 == "ime" {
                guard visible, let a = match.6, let b = match.7, let c = match.8, let d = match.9 else { continue }
                frame = rect((a, b, c, d))
            } else {
                frame = visible ? rect((match.2, match.3, match.4, match.5)) : nil
            }
            guard let frame else { continue }
            seen.insert(name)
            bars.append(DeviceInsets.Bar(name: name, rect: frame))
        }
        var cutouts: [DeviceInsets.Bar] = []
        for line in dump.split(whereSeparator: \.isNewline) where line.contains("mDisplayCutout=") {
            guard let bounds = line.firstMatch(of: /Bounds=\[(.*?)\]\s*,?\s*cutoutPath/) ?? line.firstMatch(of: /Bounds=\[(.*?)\]\}/) else { continue }
            let rects = bounds.1.matches(of: /Rect\((-?\d+), (-?\d+) - (-?\d+), (-?\d+)\)/).compactMap { rect(($0.1, $0.2, $0.3, $0.4)) }
            if !rects.isEmpty {
                cutouts = rects.map { DeviceInsets.Bar(name: "Display cutout", rect: $0) }
                break
            }
        }
        guard !bars.isEmpty || !cutouts.isEmpty else { return nil }
        return DeviceInsets(width: Double(width), height: Double(height), bars: bars, cutouts: cutouts, source: "what the device says")
    }
}

// MARK: iOS

/// iPhones and iPads say nothing of their safe area outside an app, and it is the same for every one of a model: a table of the sizes
/// of the screens, in points, by what the system keeps. The numbers are Apple's: `safeAreaInsets` of a window.
public enum IOSInsets {
    struct Model {
        var width: Double
        var height: Double
        var top: Double
        var bottom: Double
        /// The hole in the top edge, in points: its width, height and distance from the top; nil for none.
        var cutout: (name: String, width: Double, height: Double, y: Double)?
        var name: String
    }

    private static let island = (name: "Dynamic Island", width: 126.0, height: 37.0)

    static let models: [Model] = [
        Model(width: 440, height: 956, top: 62, bottom: 34, cutout: (island.name, 126, 37, 14), name: "iPhone 16 Pro Max"),
        Model(width: 402, height: 874, top: 62, bottom: 34, cutout: (island.name, 126, 37, 14), name: "iPhone 16 Pro, 17"),
        Model(width: 430, height: 932, top: 59, bottom: 34, cutout: (island.name, 126, 37, 11), name: "iPhone Plus, 14 and 15 Pro Max"),
        Model(width: 393, height: 852, top: 59, bottom: 34, cutout: (island.name, 126, 37, 11), name: "iPhone 14 Pro, 15, 16"),
        Model(width: 428, height: 926, top: 47, bottom: 34, cutout: ("Notch", 209, 30, 0), name: "iPhone 12 and 13 Pro Max, 14 Plus"),
        Model(width: 390, height: 844, top: 47, bottom: 34, cutout: ("Notch", 209, 30, 0), name: "iPhone 12, 13, 14"),
        Model(width: 375, height: 812, top: 44, bottom: 34, cutout: ("Notch", 209, 30, 0), name: "iPhone X, XS, 11 Pro"),
        Model(width: 360, height: 780, top: 50, bottom: 34, cutout: ("Notch", 209, 30, 0), name: "iPhone 12 and 13 mini"),
        Model(width: 414, height: 896, top: 48, bottom: 34, cutout: ("Notch", 209, 30, 0), name: "iPhone XR, 11, XS Max"),
        Model(width: 414, height: 736, top: 20, bottom: 0, cutout: nil, name: "iPhone Plus (home button)"),
        Model(width: 375, height: 667, top: 20, bottom: 0, cutout: nil, name: "iPhone SE, 8 (home button)"),
        Model(width: 320, height: 568, top: 20, bottom: 0, cutout: nil, name: "iPhone SE (1st generation)")
    ]

    /// The insets of a screen of this size in points, turned as `landscape` says. Nil for a size that is not known.
    public static func insets(pointWidth: Double, pointHeight: Double, scale: Double, landscape: Bool) -> DeviceInsets? {
        let (short, long) = (min(pointWidth, pointHeight), max(pointWidth, pointHeight))
        var top: Double, bottom: Double, name: String
        var cutout: (name: String, width: Double, height: Double, y: Double)?
        if let model = models.first(where: { abs($0.width - short) < 1.5 && abs($0.height - long) < 1.5 }) {
            (top, bottom, cutout, name) = (model.top, model.bottom, model.cutout, model.name)
        } else if short >= 700 {
            // an iPad: a status bar, and a home indicator on the ones that have no button
            (top, bottom, cutout, name) = (24, 20, nil, "iPad")
        } else {
            return nil
        }
        let pixelWidth = (landscape ? long : short) * scale, pixelHeight = (landscape ? short : long) * scale
        var bars: [DeviceInsets.Bar] = []
        var holes: [DeviceInsets.Bar] = []
        if short >= 700 {
            // an iPad has the same bars turned either way
            bars.append(.init(name: "Status bar", rect: .init(x: 0, y: 0, width: pixelWidth, height: top * scale)))
            if bottom > 0 { bars.append(.init(name: "Home indicator", rect: .init(x: 0, y: pixelHeight - bottom * scale, width: pixelWidth, height: bottom * scale))) }
        } else if !landscape {
            bars.append(.init(name: "Status bar", rect: .init(x: 0, y: 0, width: pixelWidth, height: top * scale)))
            if bottom > 0 { bars.append(.init(name: "Home indicator", rect: .init(x: 0, y: pixelHeight - bottom * scale, width: pixelWidth, height: bottom * scale))) }
            if let cutout {
                holes.append(.init(name: cutout.name, rect: .init(x: (pixelWidth - cutout.width * scale) / 2, y: cutout.y * scale,
                                                                  width: cutout.width * scale, height: cutout.height * scale)))
            }
        } else {
            // turned on its side the status bar goes, the cutout is at the left and its side of the screen is kept for it, and the home
            // indicator gets thinner
            let side = cutout == nil ? 0 : top
            if side > 0 {
                bars.append(.init(name: "Cutout side", rect: .init(x: 0, y: 0, width: side * scale, height: pixelHeight)))
                bars.append(.init(name: "Cutout side", rect: .init(x: pixelWidth - side * scale, y: 0, width: side * scale, height: pixelHeight)))
            }
            if bottom > 0 { bars.append(.init(name: "Home indicator", rect: .init(x: 0, y: pixelHeight - 21 * scale, width: pixelWidth, height: 21 * scale))) }
            if let cutout {
                holes.append(.init(name: cutout.name, rect: .init(x: cutout.y * scale, y: (pixelHeight - cutout.width * scale) / 2,
                                                                  width: cutout.height * scale, height: cutout.width * scale)))
            }
        }
        return DeviceInsets(width: pixelWidth, height: pixelHeight, bars: bars, cutouts: holes, source: "the known sizes of \(name)")
    }
}
