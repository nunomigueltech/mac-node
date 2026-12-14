// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "mac-node",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "MacRunCore"),
        .executableTarget(name: "mac-run", dependencies: ["MacRunCore"]),
        .testTarget(name: "MacRunCoreTests", dependencies: ["MacRunCore"]),
    ],
    swiftLanguageModes: [.v6]
)
