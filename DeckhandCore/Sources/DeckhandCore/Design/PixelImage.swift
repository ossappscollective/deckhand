import CoreGraphics
import Foundation
import ImageIO

/// The pixels of a picture of a screen, as they are: a PNG from the device, not the JPEG that is sent to a model, so that the colour
/// read off it is the colour on the screen.
public struct PixelImage: Sendable {
    public let width: Int
    public let height: Int
    /// Four bytes a pixel: red, green, blue, alpha, a row after another.
    private let bytes: [UInt8]

    public init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        // drawn in the colour space of the picture, so that nothing is converted: the numbers are the ones the device wrote, which are
        // the ones a design has (a colour managed to sRGB would not be the colour of the hex in the app)
        var spaces: [CGColorSpace] = []
        if let own = image.colorSpace, own.model == .rgb { spaces.append(own) }
        spaces.append(CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
        var drawn = false
        for space in spaces where !drawn {
            drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    public func contains(x: Int, y: Int) -> Bool { x >= 0 && y >= 0 && x < width && y < height }

    public func color(atX x: Int, y: Int) -> DesignColor? {
        guard contains(x: x, y: y) else { return nil }
        let index = (y * width + x) * 4
        return DesignColor(red: bytes[index], green: bytes[index + 1], blue: bytes[index + 2], alpha: bytes[index + 3])
    }

    /// The pixels around a point, a square of `2 * radius + 1`, for a loupe; a pixel outside the picture is nil.
    public func neighbourhood(aroundX x: Int, y: Int, radius: Int) -> [[DesignColor?]] {
        (-radius...radius).map { dy in (-radius...radius).map { dx in color(atX: x + dx, y: y + dy) } }
    }
}
