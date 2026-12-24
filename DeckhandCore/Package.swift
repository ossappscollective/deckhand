// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeckhandCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DeckhandCore", targets: ["DeckhandCore"]),
        // For the dev-only NFS harness in Benchmarks/NFSHarness, a separate package.
        .library(name: "DriveKit", targets: ["DriveKit"]),
        .library(name: "DriveNFS", targets: ["DriveNFS"])
    ],
    targets: [
        // What a mounted device looks like to the layers that put it on the Mac (`DeviceFileSystem`).
        .target(name: "DriveKit"),
        // The NFS v3 server behind the "drive" mount, and the adb sync client behind a device's `DeviceFileSystem`.
        // Separate targets so each builds and tests on its own.
        .target(name: "DriveNFS", dependencies: ["DriveKit"]),
        .target(name: "DriveAdb", dependencies: ["DriveKit"]),
        // The File Provider side: the tree, paging, change tracking and thumbnails a Finder location is served from.
        .target(name: "DriveProvider", dependencies: ["DriveKit"]),
        .target(name: "DeckhandCore", dependencies: ["DriveKit", "DriveNFS", "DriveAdb", "DriveProvider"]),
        .testTarget(name: "DriveNFSTests", dependencies: ["DriveNFS", "DriveKit"]),
        .testTarget(name: "DriveAdbTests", dependencies: ["DriveAdb", "DriveKit"]),
        .testTarget(name: "DriveProviderTests", dependencies: ["DriveProvider", "DriveKit"]),
        .testTarget(name: "DeckhandCoreTests", dependencies: ["DeckhandCore"])
    ]
)
