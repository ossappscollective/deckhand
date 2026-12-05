import CryptoKit
import Foundation

public enum InspectorDylibError: LocalizedError, Equatable, CustomStringConvertible {
    case notBuilt
    case install(String)

    public var description: String {
        switch self {
        case .notBuilt: "This build of Deckhand has no view inspector for simulators. DeckhandInspector/build.sh makes it."
        case .install(let reason): "Could not install the view inspector: \(reason)"
        }
    }

    public var errorDescription: String? { description }
}

/// The inspector library that is part of the app, and the private copy of it a simulator loads. Like the camera's, each
/// version has a path of its own: a simulator's dyld rejects a replaced library at the same path.
public struct InspectorDylib: Sendable {
    public static let fileName = "DeckhandInspector.dylib"

    private let bundled: @Sendable () -> String?
    private let supportDirectory: String

    public init(supportDirectory: String = NSHomeDirectory() + "/Library/Application Support/Deckhand/Inspector",
                bundled: @escaping @Sendable () -> String? = { nil }) {
        self.supportDirectory = supportDirectory
        self.bundled = bundled
    }

    /// The library itself: the app carries it zipped, and a plain file is used as it is.
    private func unpacked(_ path: String) throws -> String {
        guard path.hasSuffix(".zip") else { return path }
        let directory = NSTemporaryDirectory() + "deckhand-inspector-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", path, directory]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw InspectorDylibError.install("the library could not be unpacked") }
        let found = (try? FileManager.default.contentsOfDirectory(atPath: directory))?.first { $0.hasSuffix(".dylib") }
        guard let found else { throw InspectorDylibError.install("the library is not in the archive") }
        return "\(directory)/\(found)"
    }

    public var isAvailable: Bool { bundled().map { FileManager.default.isReadableFile(atPath: $0) } ?? false }

    public func install() throws -> String {
        guard let bundle = bundled(), FileManager.default.isReadableFile(atPath: bundle) else { throw InspectorDylibError.notBuilt }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: try unpacked(bundle)))
            let hash = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
            let directory = "\(supportDirectory)/\(hash)"
            let destination = "\(directory)/\(Self.fileName)"
            if !FileManager.default.fileExists(atPath: destination) {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                // byte for byte: the linker's own signature is what the simulator accepts
                try data.write(to: URL(fileURLWithPath: destination), options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination)
            }
            return destination
        } catch {
            throw InspectorDylibError.install(error.localizedDescription)
        }
    }
}
