// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "mac-node",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "XCDriverCore", targets: ["XCDriverCore"])
    ],
    targets: [
        .target(name: "MacRunCore", dependencies: ["UICore", "XCDriverCore"]),
        .executableTarget(name: "mac-run", dependencies: ["MacRunCore"]),
        .testTarget(name: "MacRunCoreTests", dependencies: ["MacRunCore"]),
        .target(name: "DispatchCore", dependencies: ["MacRunCore"]),
        .executableTarget(name: "mac-node-dispatch", dependencies: ["DispatchCore"]),
        .testTarget(name: "DispatchCoreTests", dependencies: ["DispatchCore"]),
        .target(name: "UICore"),
        .executableTarget(name: "macui", dependencies: ["UICore"]),
        .testTarget(name: "UICoreTests", dependencies: ["UICore"]),
        .target(name: "XCDriverCore", dependencies: ["UICore"]),
        .testTarget(name: "XCDriverCoreTests", dependencies: ["XCDriverCore"]),
    ],
    swiftLanguageModes: [.v6]
)
