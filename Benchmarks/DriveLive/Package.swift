// swift-tools-version: 6.0
import PackageDescription

// A dev-only tool: mounts one device with the real drive stack (the same DriveMountService the app uses), does a few clean
// file operations on the volume and ejects it. Never shipped. Run only on purpose, on a Mac where a kernel panic is acceptable.
let package = Package(
    name: "DriveLive",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../DeckhandCore")],
    targets: [
        .executableTarget(name: "DriveLive", dependencies: [.product(name: "DeckhandCore", package: "DeckhandCore")])
    ]
)
