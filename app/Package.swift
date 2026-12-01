// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "EasyMacDSP",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/S4kr0s/EasyKit.git", from: "1.0.0")],
    targets: [
        .target(name: "UR44Kit"),
        .executableTarget(name: "EasyMacDSP", dependencies: ["UR44Kit", "EasyKit", .product(name: "EasyUpdater", package: "EasyKit")], path: "Sources/UR44Mixer"),
        .executableTarget(name: "ur44check", dependencies: ["UR44Kit"]),
        .testTarget(name: "EasyMacDSPTests", dependencies: ["EasyMacDSP"]),
        .testTarget(name: "UR44KitTests", dependencies: ["UR44Kit"]),
    ],
    swiftLanguageModes: [.v5]
)
