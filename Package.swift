// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "mac-node",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "XCDriverCore", targets: ["XCDriverCore"]),
        // libInject.dylib, loaded into the hidden copy of an app that a live session drives.
        .library(name: "Inject", type: .dynamic, targets: ["Inject"]),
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
        .target(name: "InjectBoot"),
        // The proof matches the module name in the app's window class names, so it must stay "Inject".
        .target(name: "Inject", dependencies: ["InjectBoot", "UICore", "XCDriverCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ],
    swiftLanguageModes: [.v6]
)
