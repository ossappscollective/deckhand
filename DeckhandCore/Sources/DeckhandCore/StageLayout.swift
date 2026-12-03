import CoreGraphics

/// One device on the stage, as far as laying it out is concerned.
public struct StageItem: Equatable, Sendable {
    public var id: String
    /// Width over height of the picture as it is shown (a simulator held in landscape is wider than it is tall).
    public var aspect: CGFloat
    /// The strip of buttons under the picture; it is part of the pane but not of the picture.
    public var bar: CGFloat
    /// The narrowest the pane can be: the strip of buttons does not shrink with the picture, so a narrow picture is
    /// centred in a pane as wide as its buttons need.
    public var minimumWidth: CGFloat

    public init(id: String, aspect: CGFloat, bar: CGFloat, minimumWidth: CGFloat = 0) {
        self.id = id
        self.aspect = aspect
        self.bar = bar
        self.minimumWidth = minimumWidth
    }

    /// What a phone is when its screen has not been seen yet.
    public static let defaultAspect: CGFloat = 9 / 19.5
}

/// How the panes of the stage sit in the window.
public enum StageArrangement: String, CaseIterable, Codable, Sendable {
    /// Whichever of the others shows the pictures biggest.
    case auto
    /// Side by side.
    case row
    /// One above the other.
    case column
    /// Two columns, so four panes are two by two.
    case grid
}

/// Where the panes of the stage go: every picture has the same height, and its width follows its shape, so that the
/// pictures are as big as the window allows without a bar beside any of them.
public struct StageLayout: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        public var id: String
        /// The whole pane: header, picture and button strip.
        public var frame: CGRect
        /// The picture inside it, centred when the pane is wider than the picture.
        public var picture: CGRect
    }

    /// In the order they are shown: left to right, then top to bottom.
    public var cells: [Cell]
    /// What `auto` became, or what was asked for.
    public var arrangement: StageArrangement
    /// The ids of the rows, top to bottom.
    public var rows: [[String]]
    /// The height every picture has.
    public var pictureHeight: CGFloat

    public var order: [String] { cells.map(\.id) }

    /// The sum of the areas of the pictures: what auto maximises.
    public var pictureArea: CGFloat { cells.reduce(0) { $0 + $1.picture.width * $1.picture.height } }

    public func cell(at point: CGPoint) -> Cell? {
        cells.first { $0.frame.contains(point) }
    }

    /// The cell whose middle is nearest to `point`, for dropping a pane that is being dragged.
    public func nearestCell(to point: CGPoint) -> Cell? {
        cells.min { distance($0.frame, point) < distance($1.frame, point) }
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(rect.midX - point.x, rect.midY - point.y)
    }

    public static let maximumPanes = 4

    /// How much bigger the pictures must get, as a share, for auto order to take another order than the one given.
    static let minimumOrderGain: CGFloat = 0.1

    /// Lays `items` out in `available`.
    /// - Parameters:
    ///   - arrangement: how the panes are set; `auto` tries them all.
    ///   - autoOrder: whether the panes may change places when that makes the pictures bigger. The order given is kept
    ///     whenever another order is no better.
    ///   - header: the height of the strip over each picture.
    ///   - gap: the space between panes.
    public static func make(items: [StageItem], in available: CGSize, arrangement: StageArrangement = .auto,
                            autoOrder: Bool = false, header: CGFloat = 26, gap: CGFloat = 1) -> StageLayout {
        guard !items.isEmpty else { return StageLayout(cells: [], arrangement: arrangement, rows: [], pictureHeight: 0) }
        let items = Array(items.prefix(maximumPanes))
        let shapes: [StageArrangement] = arrangement == .auto ? [.row, .grid, .column] : [arrangement]
        var best: StageLayout?
        for (index, order) in orders(of: items, all: autoOrder).enumerated() {
            for shape in shapes {
                let candidate = place(rows(order, shape), shape: shape, in: available, header: header, gap: gap)
                // strictly better: a tie keeps the earlier one, which is the order that was given and the row. Another
                // order has to be clearly better: a few pixels more are not worth moving panes about while the window is resized
                let margin = index == 0 ? 0.5 : (best?.pictureArea ?? 0) * minimumOrderGain
                if candidate.pictureArea > (best?.pictureArea ?? -1) + margin { best = candidate }
            }
        }
        return best!
    }

    /// The order given, and with `all` every other one, the ones nearest to it first.
    private static func orders(of items: [StageItem], all: Bool) -> [[StageItem]] {
        guard all, items.count > 1 else { return [items] }
        func permutations(_ indices: [Int]) -> [[Int]] {
            guard indices.count > 1 else { return [indices] }
            return indices.flatMap { index in
                permutations(indices.filter { $0 != index }).map { [index] + $0 }
            }
        }
        func inversions(_ order: [Int]) -> Int {
            order.indices.reduce(0) { total, i in total + order[(i + 1)...].filter { $0 < order[i] }.count }
        }
        return permutations(Array(items.indices))
            .map { (order: $0, inversions: inversions($0)) }
            .sorted { $0.inversions < $1.inversions }
            .map { $0.order.map { items[$0] } }
    }

    // MARK: Sizing the stage

    /// A stage size, with the shape and picture height it was worked out for.
    public struct Fit: Equatable, Sendable {
        public var size: CGSize
        public var shape: StageArrangement
        public var pictureHeight: CGFloat
    }

    /// The size of a stage in which every picture is `pictureHeight` tall and nothing is left over: no bar beside a
    /// picture, no room under it. `shape` is a concrete one (`auto` counts as a row).
    public static func naturalSize(of items: [StageItem], shape: StageArrangement, pictureHeight: CGFloat,
                                   header: CGFloat = 26, gap: CGFloat = 1) -> CGSize {
        let rows = rows(Array(items.prefix(maximumPanes)), shape)
        var width: CGFloat = 0
        var height = gap * CGFloat(max(rows.count - 1, 0))
        for row in rows {
            let widths = paneWidths(of: row, pictureHeight: pictureHeight, room: .infinity)
            width = max(width, widths.reduce(0, +) + gap * CGFloat(row.count - 1))
            height += header + pictureHeight + (row.map(\.bar).max() ?? 0)
        }
        return CGSize(width: width.rounded(.up), height: height.rounded(.up))
    }

    /// The stage to give a window so that the pictures keep the height they have: the size they need, in the shape
    /// (of those `arrangement` allows) with the biggest pictures, side by side first, among the sizes `fits`
    /// accepts (the ones the screen has room for). With `mayShrink`, pictures too big for `fits` get as tall as it
    /// allows; without, nil is the answer when they do not fit.
    public static func fit(items: [StageItem], arrangement: StageArrangement, pictureHeight: CGFloat, mayShrink: Bool,
                           header: CGFloat = 26, gap: CGFloat = 1, fits: (CGSize) -> Bool) -> Fit? {
        guard !items.isEmpty, pictureHeight > 0 else { return nil }
        func size(_ shape: StageArrangement, _ height: CGFloat) -> CGSize {
            naturalSize(of: items, shape: shape, pictureHeight: height, header: header, gap: gap)
        }
        var best: Fit?
        for shape in arrangement == .auto ? [StageArrangement.row, .grid, .column] : [arrangement] {
            var height = pictureHeight
            if !fits(size(shape, height)) {
                guard mayShrink, fits(size(shape, 1)) else { continue }
                // the size grows with the height, so the tallest one that fits is found by halving
                var low: CGFloat = 1, high = height
                for _ in 0..<30 {
                    let middle = (low + high) / 2
                    if fits(size(shape, middle)) { low = middle } else { high = middle }
                }
                height = low.rounded(.down)
            }
            let candidate = Fit(size: size(shape, height), shape: shape, pictureHeight: height)
            // the shapes are tried side by side first: another one has to give bigger pictures to replace it
            if let current = best, candidate.pictureHeight <= current.pictureHeight + 0.5 { continue }
            best = candidate
        }
        return best
    }

    private static func rows(_ order: [StageItem], _ shape: StageArrangement) -> [[StageItem]] {
        switch shape {
        case .row, .auto: return [order]
        case .column: return order.map { [$0] }
        case .grid: return stride(from: 0, to: order.count, by: 2).map { Array(order[$0..<min($0 + 2, order.count)]) }
        }
    }

    private static func place(_ rows: [[StageItem]], shape: StageArrangement, in available: CGSize, header: CGFloat,
                              gap: CGFloat) -> StageLayout {
        // one height for every picture: the narrowest row sets it, or the height the rows stack to
        var byWidth = CGFloat.infinity
        var chrome: CGFloat = 0
        for row in rows {
            byWidth = min(byWidth, tallestPicture(in: row, room: available.width - gap * CGFloat(row.count - 1)))
            chrome += header + (row.map(\.bar).max() ?? 0)
        }
        let byHeight = (available.height - gap * CGFloat(rows.count - 1) - chrome) / CGFloat(rows.count)
        let height = max(min(byWidth, byHeight), 0)
        let total = chrome + height * CGFloat(rows.count) + gap * CGFloat(rows.count - 1)
        var y = (available.height - total) / 2
        var cells: [Cell] = []
        for row in rows {
            let bar = row.map(\.bar).max() ?? 0
            let widths = paneWidths(of: row, pictureHeight: height, room: available.width - gap * CGFloat(row.count - 1))
            var x = (available.width - widths.reduce(0, +) - gap * CGFloat(row.count - 1)) / 2
            for (item, width) in zip(row, widths) {
                let picture = item.aspect * height
                cells.append(Cell(id: item.id, frame: CGRect(x: x, y: y, width: width, height: header + height + bar),
                                  picture: CGRect(x: x + (width - picture) / 2, y: y + header, width: picture, height: height)))
                x += width + gap
            }
            y += header + height + bar + gap
        }
        return StageLayout(cells: cells, arrangement: shape, rows: rows.map { $0.map(\.id) }, pictureHeight: height)
    }

    /// The width of each pane of a row for pictures of this height: the picture, or what its buttons need if that is
    /// more. When the buttons of all the panes cannot fit side by side they are left to overflow rather than shrink
    /// the pictures to nothing.
    private static func paneWidths(of row: [StageItem], pictureHeight: CGFloat, room: CGFloat) -> [CGFloat] {
        let buttonsFit = row.reduce(0) { $0 + $1.minimumWidth } <= room
        return row.map { max($0.aspect * pictureHeight, buttonsFit ? $0.minimumWidth : 0) }
    }

    /// The height the pictures of a row can have before the row is wider than `room`.
    private static func tallestPicture(in row: [StageItem], room: CGFloat) -> CGFloat {
        let byShape = room / max(row.reduce(0) { $0 + $1.aspect }, 0.01)
        func width(_ height: CGFloat) -> CGFloat { paneWidths(of: row, pictureHeight: height, room: room).reduce(0, +) }
        guard width(byShape) > room else { return byShape }
        // the width grows with the height, so the biggest one that fits is found by halving
        var fits: CGFloat = 0, tooBig = byShape
        for _ in 0..<40 {
            let middle = (fits + tooBig) / 2
            if width(middle) <= room { fits = middle } else { tooBig = middle }
        }
        return fits
    }
}
