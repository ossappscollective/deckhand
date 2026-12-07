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

    // MARK: Joining

    /// The pieces of a recording that was longer than a phone's recorder takes at once, as one file: the streams are copied, not
    /// encoded again, so it takes no time. The pieces go when it worked.
    public func join(_ parts: [String], into destination: String) async throws {
        guard let ffmpeg = locate() else { throw MissingToolError(.ffmpeg, for: "Joining the parts of a recording") }
        let list = NSTemporaryDirectory() + "deckhand-concat-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: list) }
        try Self.concatList(parts).write(toFile: list, atomically: true, encoding: .utf8)
        try await withDeadline(.seconds(600), "ffmpeg") {
            try await runner.run(ffmpeg, ["-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", list, "-c", "copy",
                                          "-movflags", "+faststart", destination])
        }
        for part in parts where part != destination { try? FileManager.default.removeItem(atPath: part) }
    }

    static func concatList(_ parts: [String]) -> String {
        parts.map { "file '" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: "\n") + "\n"
    }

    // MARK: GIF

    /// A GIF is 256 colours a frame, so each gets the palette that suits the whole video, and the picture is narrower and slower
    /// than the video: 320 pixels and 10 frames a second. What makes it big is how much of the screen changes (a map that scrolls is
    /// 7 MB for ten seconds, a screen that is mostly still a few hundred KB), not how it is encoded.
    static func gifArguments(from video: String, to destination: String, width: Int, fps: Int) -> [String] {
        ["-v", "error", "-y", "-i", video,
         "-vf", "fps=\(fps),scale=\(width):-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=128[p];[b][p]paletteuse=dither=bayer:bayer_scale=4",
         "-loop", "0", destination]
    }

    /// A GIF of a video, next to it. The video stays.
    public func gif(from video: String, width: Int = 320, fps: Int = 10) async throws -> String {
        guard let ffmpeg = locate() else { throw MissingToolError(.ffmpeg, for: "Making a GIF") }
        let destination = (video as NSString).deletingPathExtension + ".gif"
        do {
            try await withDeadline(.seconds(1800), "ffmpeg") {
                try await runner.run(ffmpeg, Self.gifArguments(from: video, to: destination, width: min(max(width, 80), 1080),
                                                               fps: min(max(fps, 1), 30)))
            }
        } catch {
            try? FileManager.default.removeItem(atPath: destination)
            if let failure = error as? ShellError, failure.exitCode != 124 {
                // a phone records a frame when the screen changes: one that did not change has a picture and no length
                throw ShellError(command: "ffmpeg", exitCode: failure.exitCode,
                                 stderr: "A GIF could not be made of this video. A recording in which nothing moved on the screen is a single picture, which cannot be one.")
            }
            throw error
        }
        return destination
    }
}
