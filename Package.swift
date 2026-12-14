// swift-tools-version:5.9
import PackageDescription

let strict: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
    name: "hostwatch",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "HostwatchCore", targets: ["HostwatchCore"]),
        .executable(name: "hostwatch", targets: ["hostwatch"]),
        .executable(name: "HostwatchBar", targets: ["HostwatchBar"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0")
    ],
    targets: [
        .target(name: "HostwatchCore", swiftSettings: strict),
        .executableTarget(
            name: "hostwatch",
            dependencies: [
                "HostwatchCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: strict),
        .executableTarget(
            name: "HostwatchBar",
            dependencies: ["HostwatchCore"],
            swiftSettings: strict),
        .testTarget(
            name: "HostwatchCoreTests",
            dependencies: ["HostwatchCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: strict),
        .testTarget(
            name: "HostwatchCLITests",
            dependencies: ["hostwatch"]),
    ]
)
