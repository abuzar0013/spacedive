// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Spacedive",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Spacedive", path: "Sources/Spacedive"),
        .testTarget(name: "SpacediveTests", dependencies: ["Spacedive"], path: "Tests"),
    ]
)
