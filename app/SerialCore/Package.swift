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
        // Bridge protocol v1, native side: strict validation and request handling (docs/protocol.md).
        .target(name: "Bridge"),
        .testTarget(name: "SerialCoreTests", dependencies: ["SerialCore"]),
        .testTarget(name: "BridgeTests", dependencies: ["Bridge"]),
    ]
)
