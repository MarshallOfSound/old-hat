// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OldHat",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "OldHatCore"),
        .target(name: "LaunchRules"),
        .executableTarget(name: "OldHat", dependencies: ["OldHatCore", "LaunchRules"]),
        .executableTarget(name: "OldHatBlocker", dependencies: ["LaunchRules"],
                          linkerSettings: [.linkedLibrary("EndpointSecurity"), .linkedLibrary("bsm")]),
        .testTarget(name: "OldHatCoreTests", dependencies: ["OldHatCore"]),
        .testTarget(name: "LaunchRulesTests", dependencies: ["LaunchRules"]),
    ]
)
