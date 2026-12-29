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
        .target(name: "MacRunCore", dependencies: ["LiveCopyCore", "UICore", "XCDriverCore"]),
        // What mac-run and the hidden-UI test layer both need to start and drive a hidden copy.
        .target(name: "LiveCopyCore", dependencies: ["XCDriverCore"]),
        .executableTarget(name: "mac-run", dependencies: ["MacRunCore"]),
        .testTarget(name: "MacRunCoreTests", dependencies: ["MacRunCore", "LiveCopyCore"]),
        .target(name: "DispatchCore", dependencies: ["MacRunCore"]),
        .executableTarget(name: "mac-node-dispatch", dependencies: ["DispatchCore"]),
        .testTarget(name: "DispatchCoreTests", dependencies: ["DispatchCore"]),
        .target(name: "UICore"),
        .executableTarget(name: "macui", dependencies: ["UICore"]),
        .testTarget(name: "UICoreTests", dependencies: ["UICore"]),
        .target(name: "XCDriverCore", dependencies: ["UICore"]),
        .testTarget(name: "XCDriverCoreTests", dependencies: ["XCDriverCore"]),
        // libAccessibility holds the two functions that automation.c interposes.
        .target(name: "InjectBoot", linkerSettings: [.linkedLibrary("Accessibility")]),
        // The proof matches the module name in the app's window class names, so it must stay "Inject".
        .target(name: "Inject", dependencies: ["InjectBoot", "UICore", "XCDriverCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // The harness's cursor on windows of the test's own process, which stay transparent and never become active:
        // a macOS update that breaks a cursor fails these.
        .testTarget(name: "InjectTests", dependencies: ["Inject"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // XCUITest's names over a hidden copy. A `hidden-ui` job compiles it from source with the client's UI tests; it is
        // a test target here only so that `swift test` compiles it too.
        .testTarget(
            name: "HiddenUILayer", dependencies: ["LiveCopyCore", "UICore", "XCDriverCore"], path: "HiddenUILayer",
            swiftSettings: [.swiftLanguageMode(.v5)]),
    ],
    swiftLanguageModes: [.v6]
)
