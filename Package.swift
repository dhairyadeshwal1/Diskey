// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Diskey",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "Diskey", targets: ["Diskey"])],
    targets: [
        .target(name: "DiskeyCore"),
        .executableTarget(name: "DiskeyNativeBridge"),
        .executableTarget(name: "Diskey", dependencies: ["DiskeyCore"]),
        .testTarget(name: "DiskeyCoreTests", dependencies: ["DiskeyCore"]),
        .testTarget(name: "DiskeyAppTests", dependencies: ["Diskey"])
    ]
)
