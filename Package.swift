// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sift",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "SiftCore"),
        .executableTarget(name: "Sift", dependencies: ["SiftCore"]),
        .executableTarget(name: "sift-tool", dependencies: ["SiftCore"]),
        .testTarget(name: "SiftCoreTests", dependencies: ["SiftCore"]),
    ],
    swiftLanguageModes: [.v5]
)
