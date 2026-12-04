import CoreMedia
import CoreVideo
import IOSurface
import Testing
@testable import DeckhandCore

@Suite("Simulator framebuffer")
struct SimulatorFramebufferTests {
    @Test("SimulatorKit is searched in both places Xcode has kept it")
    func simulatorKitPaths() {
        let paths = SimulatorKitPaths.simulatorKit(developerDirectory: "/Applications/Xcode.app/Contents/Developer")
        #expect(paths == [
            "/Applications/Xcode.app/Contents/Developer/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
            "/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit"
        ])
    }

    @Test("the largest plane is the screen")
    func largestPlane() {
        #expect(FramebufferPick.index(of: [(100, 100), (1206, 2622), (640, 480)]) == 1)
        #expect(FramebufferPick.index(of: [(0, 0), (0, 10)]) == nil)
        #expect(FramebufferPick.index(of: []) == nil)
    }

    @Test("a surface becomes a frame of its own size, and a new size a new format")
    func converter() throws {
        func surface(_ width: Int, _ height: Int) throws -> IOSurfaceRef {
            let properties: [IOSurfacePropertyKey: Any] = [
                .width: width, .height: height, .bytesPerElement: 4,
                .pixelFormat: kCVPixelFormatType_32BGRA
            ]
            return try #require(IOSurfaceCreate(properties as CFDictionary))
        }
        let converter = IOSurfaceFrameConverter()
        let first = try #require(converter.frame(surface: try surface(120, 260)))
        #expect(first.width == 120 && first.height == 260)
        let turned = try #require(converter.frame(surface: try surface(260, 120)))
        #expect(turned.width == 260 && turned.height == 120)
        let description = try #require(CMSampleBufferGetFormatDescription(turned.sampleBuffer))
        #expect(CMVideoFormatDescriptionGetDimensions(description).width == 260)
    }
}
