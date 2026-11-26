// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
    .defaultIsolation(nil),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "GreedKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "GreedProtocol", targets: ["GreedProtocol"]),
        .library(name: "GreedSupport", targets: ["GreedSupport"]),
        .library(name: "GreedProxy", targets: ["GreedProxy"]),
        .library(name: "GreedPhoneKit", targets: ["GreedPhoneKit"]),
        .library(name: "GreedLink", targets: ["GreedLink"]),
        .library(name: "GreedHelperProtocol", targets: ["GreedHelperProtocol"]),
        .library(name: "GreedMacNet", targets: ["GreedMacNet"]),
        .executable(name: "greedctl", targets: ["greedctl"]),
        .executable(name: "greedd", targets: ["greedd"]),
    ],
    targets: [
        .target(name: "GreedProtocol", swiftSettings: strict),
        .target(name: "GreedCShims"),
        .target(name: "GreedSupport", dependencies: ["GreedProtocol", "GreedCShims"], swiftSettings: strict),
        .target(name: "GreedProxy", dependencies: ["GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .target(name: "GreedPhoneKit", dependencies: ["GreedProxy", "GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .target(name: "GreedLink", dependencies: ["GreedProxy", "GreedProtocol", "GreedSupport", "GreedHelperProtocol", "GreedMacNet"], swiftSettings: strict),
        .target(name: "GreedTestSupport", dependencies: ["GreedProxy"], path: "Tests/GreedTestSupport", swiftSettings: strict),
        .executableTarget(
            name: "greedctl",
            dependencies: ["GreedLink", "GreedProxy", "GreedProtocol", "GreedSupport", "GreedTestSupport", "GreedHelperProtocol", "GreedMacNet"],
            swiftSettings: strict
        ),
        .target(name: "GreedHelperProtocol", swiftSettings: strict),
        .target(name: "GreedMacShims"),
        .target(
            name: "GreedMacNet",
            dependencies: ["GreedHelperProtocol", "GreedMacShims"],
            swiftSettings: strict,
            linkerSettings: [.linkedFramework("SystemConfiguration", .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "greedd",
            dependencies: ["GreedMacNet", "GreedHelperProtocol", "GreedMacShims"],
            swiftSettings: strict
        ),
        .testTarget(name: "GreedHelperProtocolTests", dependencies: ["GreedHelperProtocol"], swiftSettings: strict),
        .testTarget(
            name: "GreedMacNetTests",
            dependencies: ["GreedMacNet", "GreedHelperProtocol", "GreedMacShims", "greedd"],
            swiftSettings: strict
        ),
        .testTarget(name: "GreedProtocolTests", dependencies: ["GreedProtocol", "GreedSupport", "GreedTestSupport"], swiftSettings: strict),
        .testTarget(name: "GreedProxyTests", dependencies: ["GreedProxy", "GreedTestSupport"], swiftSettings: strict),
        .testTarget(
            name: "GreedLinkTests",
            dependencies: ["GreedLink", "GreedTestSupport", "GreedProxy", "GreedHelperProtocol", "GreedMacNet", "greedd"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "GreedPhoneKitTests",
            dependencies: ["GreedPhoneKit", "GreedProxy", "GreedProtocol", "GreedSupport", "GreedTestSupport"],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
