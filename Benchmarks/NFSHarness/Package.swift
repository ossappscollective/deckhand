// swift-tools-version: 6.0
import PackageDescription

// Dev only, never shipped: serves a folder through Deckhand's NFS server so that a Linux NFS client can check it.
let package = Package(
    name: "NFSHarness",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../DeckhandCore")
    ],
    targets: [
        .executableTarget(
            name: "NFSHarness",
            dependencies: [
                .product(name: "DriveKit", package: "DeckhandCore"),
                .product(name: "DriveNFS", package: "DeckhandCore")
            ])
    ]
)
