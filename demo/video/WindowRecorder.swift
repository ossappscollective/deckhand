// Records one window to an H.264 .mp4 with ScreenCaptureKit, cursor included.
// Usage: swiftc -O WindowRecorder.swift -o window-recorder && ./window-recorder <window id> <out.mp4> <stop file> [seconds]
// Stops when the stop file appears (a script cannot rely on signals), or after the seconds. Needs the Screen Recording permission.
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    var started = false

    init(url: URL, width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 14_000_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid, writer.status != .failed,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        if !started {
            writer.startWriting()
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(buffer))
            started = true
        }
        if input.isReadyForMoreMediaData { input.append(buffer) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { FileHandle.standardError.write(Data("stopped: \(error)\n".utf8)) }
}

setvbuf(stdout, nil, _IOLBF, 0)  // a script reading the pipe must see "recording" at once
let args = CommandLine.arguments
guard args.count >= 4, let windowID = UInt32(args[1]) else { print("usage: window-recorder <window id> <out.mp4> <stop file> [seconds]"); exit(2) }
let stopFile = args[3]
let seconds = args.count > 4 ? Double(args[4]) ?? 3600 : 3600

_ = NSApplication.shared  // ScreenCaptureKit needs the window server connection this sets up
var sources: [DispatchSourceSignal] = []
let stopTimer = DispatchSource.makeTimerSource(queue: .main)

_ = Task {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    guard let window = content.windows.first(where: { $0.windowID == windowID }) else { print("no such window"); exit(1) }
    let scale = 2.0
    let config = SCStreamConfiguration()
    config.width = Int(window.frame.width * scale) / 2 * 2
    config.height = Int(window.frame.height * scale) / 2 * 2
    config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    config.showsCursor = true
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.capturesAudio = false
    let recorder = try Recorder(url: URL(fileURLWithPath: args[2]), width: config.width, height: config.height)
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: recorder)
    try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames"))
    try await stream.startCapture()
    print("recording \(config.width)x\(config.height)")

    func finish() {
        Task {
            try? await stream.stopCapture()
            recorder.input.markAsFinished()
            await recorder.writer.finishWriting()
            print("saved \(args[2])")
            exit(0)
        }
    }
    try? FileManager.default.removeItem(atPath: stopFile)
    stopTimer.schedule(deadline: .now(), repeating: .milliseconds(250))
    stopTimer.setEventHandler { if FileManager.default.fileExists(atPath: stopFile) { finish() } }
    stopTimer.resume()
    for s in [SIGINT, SIGTERM] {
        signal(s, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: s, queue: .main)
        source.setEventHandler { finish() }
        source.resume()
        sources.append(source)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { finish() }
}
RunLoop.main.run()
