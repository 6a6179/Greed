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
        .executable(name: "greedctl", targets: ["greedctl"]),
    ],
    targets: [
        .target(name: "GreedProtocol", swiftSettings: strict),
        .target(name: "GreedCShims"),
        .target(name: "GreedSupport", dependencies: ["GreedProtocol", "GreedCShims"], swiftSettings: strict),
        .target(name: "GreedProxy", dependencies: ["GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .target(name: "GreedPhoneKit", dependencies: ["GreedProxy", "GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .target(name: "GreedLink", dependencies: ["GreedProxy", "GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .target(name: "GreedTestSupport", dependencies: ["GreedProxy"], path: "Tests/GreedTestSupport", swiftSettings: strict),
        .executableTarget(
            name: "greedctl",
            dependencies: ["GreedLink", "GreedProxy", "GreedProtocol", "GreedSupport", "GreedTestSupport"],
            swiftSettings: strict
        ),
        .testTarget(name: "GreedProtocolTests", dependencies: ["GreedProtocol", "GreedSupport"], swiftSettings: strict),
        .testTarget(name: "GreedProxyTests", dependencies: ["GreedProxy", "GreedTestSupport"], swiftSettings: strict),
        .testTarget(name: "GreedLinkTests", dependencies: ["GreedLink", "GreedTestSupport"], swiftSettings: strict),
        .testTarget(
            name: "GreedPhoneKitTests",
            dependencies: ["GreedPhoneKit", "GreedProxy", "GreedProtocol", "GreedSupport", "GreedTestSupport"],
            swiftSettings: strict
        ),
    ],
    swiftLanguageModes: [.v6]
)
