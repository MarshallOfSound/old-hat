// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OldHat",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "OldHatCore"),
        .executableTarget(name: "OldHat", dependencies: ["OldHatCore"]),
        .testTarget(name: "OldHatCoreTests", dependencies: ["OldHatCore"]),
    ]
)
