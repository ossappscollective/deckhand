import AVFoundation
import Foundation

/// An app in a simulator that looked for a camera. Without a virtual camera it finds none.
public struct CameraRequest: Equatable, Sendable {
    public let pid: Int
    public let appName: String
    /// What to relaunch; nil when the app's bundle could not be read.
    public let bundleId: String?

    public init(pid: Int, appName: String, bundleId: String?) {
        self.pid = pid
        self.appName = appName
        self.bundleId = bundleId
    }
}

/// Reads `log stream --style ndjson` lines of a simulator, narrowed to the camera framework. AVFoundation logs
/// `_registerVideoDevicesOnce` the first time a process lists the cameras (a capture session, a discovery session, an
/// access request, a web page asking for the camera) and nothing more of that kind afterwards, so a camera screen
/// opened a second time in the same app is told by the new `AVCaptureSession` it creates.
public enum CameraRequestParser {
    static let markers = ["_registerVideoDevicesOnce", "-[AVCaptureSession init]"]

    public static let predicate = "subsystem == \"com.apple.cameracapture\" AND ("
        + markers.map { "eventMessage CONTAINS \"\($0)\"" }.joined(separator: " OR ") + ")"

    public static func request(fromLine line: String,
                        bundleIdentifier: (String) -> String? = bundleIdentifier(ofExecutableAt:)) -> CameraRequest? {
        guard let data = line.data(using: .utf8),
              let entry = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              entry["subsystem"] as? String == "com.apple.cameracapture",
              let message = entry["eventMessage"] as? String, markers.contains(where: message.contains),
              let pid = entry["processID"] as? Int,
              let path = entry["processImagePath"] as? String,
              let bundle = appBundlePath(ofExecutableAt: path) else { return nil }
        // daemons and extensions look for cameras too; only apps are worth a question
        let name = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
        return CameraRequest(pid: pid, appName: name, bundleId: bundleIdentifier(path))
    }

    /// `/…/MobileSafari.app/MobileSafari` is the executable of the app at `/…/MobileSafari.app`.
    public static func appBundlePath(ofExecutableAt path: String) -> String? {
        // an extension inside an app (`Foo.app/PlugIns/Bar.appex/Bar`) is not the app
        guard !path.contains(".appex/"), let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    public static func bundleIdentifier(ofExecutableAt path: String) -> String? {
        guard let bundle = appBundlePath(ofExecutableAt: path) else { return nil }
        // read as a file: `Bundle` does not take the flat layout of an iOS app for a bundle on the Mac
        let info = NSDictionary(contentsOfFile: bundle + "/Info.plist")
        return info?["CFBundleIdentifier"] as? String
    }
}

/// Tells when an app in a running simulator asks for the camera, so the virtual camera can be offered at that moment
/// instead of the app finding none. One lightweight `log stream` of one subsystem per simulator.
public final class CameraRequestWatcher: @unchecked Sendable {
    private let udid: String
    private let streamer: any ByteStreaming
    private let bundleIdentifier: @Sendable (String) -> String?
    private let quietPeriod: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    /// `quietPeriod` is how long an app is left alone after a report: opening one camera screen logs several lines, and
    /// it is the next opening that is news.
    public init(udid: String, streamer: any ByteStreaming = ProcessByteStreamer(), quietPeriod: TimeInterval = 3,
                now: @escaping @Sendable () -> Date = Date.init,
                bundleIdentifier: @escaping @Sendable (String) -> String? = CameraRequestParser.bundleIdentifier(ofExecutableAt:)) {
        self.udid = udid
        self.streamer = streamer
        self.quietPeriod = quietPeriod
        self.now = now
        self.bundleIdentifier = bundleIdentifier
    }

    public func start(onRequest: @escaping @Sendable (CameraRequest) -> Void) {
        lock.withLock {
            task?.cancel()
            task = Task { [udid, streamer, bundleIdentifier, quietPeriod, now] in
                var splitter = LineSplitter()
                var lastReported: [Int: Date] = [:]
                let arguments = ["simctl", "spawn", udid, "log", "stream", "--style", "ndjson", "--level", "debug",
                                 "--predicate", CameraRequestParser.predicate]
                do {
                    for try await data in streamer.stream("/usr/bin/xcrun", arguments) {
                        for line in splitter.push(data) {
                            guard let request = CameraRequestParser.request(fromLine: line, bundleIdentifier: bundleIdentifier)
                            else { continue }
                            let time = now()
                            if let last = lastReported[request.pid], time.timeIntervalSince(last) < quietPeriod { continue }
                            lastReported[request.pid] = time
                            onRequest(request)
                        }
                    }
                } catch {
                    // the simulator shut down or log is not available: there is nothing to watch
                }
            }
        }
    }

    public func stop() {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }
}

/// Whether Deckhand may read the Mac's cameras. The system asks the first time; after a "Don't Allow" only System
/// Settings can change it.
public enum CameraAccess {
    public static let settingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"

    public static var isDenied: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        return status == .denied || status == .restricted
    }

    /// Asks the system if it has not been asked yet; whether Deckhand may use the cameras now.
    public static func request() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }
}
