// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "RateMatch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "RateMatch", targets: ["RateMatchApp"]),
        .executable(name: "ratematch-probe", targets: ["RateMatchProbe"]),
    ],
    targets: [
        // Pure logic: log parsing, track/format matching, rate choice, switch planning. No system calls.
        .target(
            name: "RateMatchCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // CoreAudio devices, the `log stream` process, Apple Music scripting and notifications.
        .target(
            name: "RateMatchSystem",
            dependencies: ["RateMatchCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RateMatchApp",
            dependencies: ["RateMatchCore", "RateMatchSystem"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RateMatchProbe",
            dependencies: ["RateMatchCore", "RateMatchSystem"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "RateMatchCoreTests",
            dependencies: ["RateMatchCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
