// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SerialCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SerialCore", targets: ["SerialCore"]),
        .library(name: "Bridge", targets: ["Bridge"]),
    ],
    targets: [
        .target(name: "SerialCore"),
        // Bridge protocol, native side: strict validation, grants, chooser core and port serving
        // (docs/protocol.md, ADR 0009, ADR 0011). UI-free: the chooser and management UI are the extension popup.
        .target(name: "Bridge", dependencies: ["SerialCore"]),
        // socat PTY pairs for tests; never linked into the app.
        .target(name: "TestSupport", path: "Sources/TestSupport"),
        .testTarget(name: "SerialCoreTests", dependencies: ["SerialCore", "TestSupport"]),
        .testTarget(name: "BridgeTests", dependencies: ["Bridge", "SerialCore", "TestSupport"]),
    ]
)
