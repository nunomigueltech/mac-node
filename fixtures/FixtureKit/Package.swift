// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FixtureKit",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "FixtureKit", targets: ["FixtureKit"]),
    ],
    targets: [
        .target(name: "FixtureKit"),
        .testTarget(name: "FixtureKitTests", dependencies: ["FixtureKit"]),
    ]
)
