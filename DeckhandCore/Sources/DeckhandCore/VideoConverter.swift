import Foundation

/// What an Android recording is saved as. The emulator records WebM (VP9) at a rate of its own choosing, 12 Mbit/s for a
/// phone screen, which is about 80 MB for a minute; the same minute is 3.5 MB as MP4 and takes two seconds to convert.
public enum RecordingFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4VeryFast = "mp4-veryfast"
    case mp4Fast = "mp4-fast"
    case mp4UltraFast = "mp4-ultrafast"
    case webm

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mp4VeryFast: "MP4, very fast"
        case .mp4Fast: "MP4, fast"
        case .mp4UltraFast: "MP4, ultra fast (bigger)"
        case .webm: "WebM, as the emulator records it"
        }
    }

    /// The x264 preset: how long the conversion takes against how small the file is. Very fast is also the smallest here, because a
    /// screen that stays still gives the slower presets nothing to find.
    var preset: String? {
        switch self {
        case .mp4VeryFast: "veryfast"
        case .mp4Fast: "fast"
        case .mp4UltraFast: "ultrafast"
        case .webm: nil
        }
    }
}

/// Turns a WebM recording into an MP4 with ffmpeg, and removes the WebM when it worked.
public struct VideoConverter: Sendable {
    private let runner: any ShellRunner
    private let locate: @Sendable () -> String?

    private static let executablePaths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]

    public init(runner: any ShellRunner = ProcessShellRunner(), locate: @escaping @Sendable () -> String? = { VideoConverter.locate() }) {
        self.runner = runner
        self.locate = locate
    }

    public static func locate(exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        executablePaths.first(where: exists)
    }

    public var isAvailable: Bool { locate() != nil }

    /// The arguments of ffmpeg. The size is made even (the format wants it), the sound is kept when there is some, and the file
    /// opens at once in a player (`faststart`).
    static func arguments(from source: String, to destination: String, preset: String) -> [String] {
        ["-v", "error", "-y", "-i", source,
         "-map", "0:v:0", "-map", "0:a:0?",
         "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
         "-c:v", "libx264", "-preset", preset, "-crf", "28", "-pix_fmt", "yuv420p",
         "-c:a", "aac", "-b:a", "96k",
         "-movflags", "+faststart", destination]
    }

    /// The path of the MP4, next to the source. The source stays when the conversion did not work.
    public func convert(_ source: String, as format: RecordingFormat) async throws -> String {
        guard let preset = format.preset else { return source }
        guard let ffmpeg = locate() else { throw MissingToolError(.ffmpeg, for: "Making an MP4 of the recording") }
        let destination = (source as NSString).deletingPathExtension + ".mp4"
        guard destination != source else { return source }
        try await withDeadline(.seconds(1800), "ffmpeg") {
            try await runner.run(ffmpeg, Self.arguments(from: source, to: destination, preset: preset))
        }
        try? FileManager.default.removeItem(atPath: source)
        return destination
    }
}
