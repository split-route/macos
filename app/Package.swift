// swift-tools-version:5.10
import PackageDescription

// Complete concurrency checking (Swift 6's rules, as warnings in Swift 5 mode): a data race the compiler can see is a
// warning in every build.
let strict: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
    name: "Splitroute",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The app owns the settings database; GRDB is its SQLite layer.
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.9.0"),
    ],
    targets: [
        .executableTarget(name: "Splitroute", dependencies: ["Design", .product(name: "GRDB", package: "GRDB.swift")], path: "Sources/Splitroute", swiftSettings: strict),
        .testTarget(name: "SplitrouteTests", dependencies: ["Splitroute"], path: "Tests/SplitrouteTests"),
        // The look: tokens, fonts and components.
        .target(name: "Design", path: "Sources/Design", resources: [.copy("Resources/Fonts")], swiftSettings: strict),
        .testTarget(name: "DesignTests", dependencies: ["Design"], path: "Tests/DesignTests"),
    ]
)
