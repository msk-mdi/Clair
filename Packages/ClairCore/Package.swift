// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClairCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ClairCore", targets: ["ClairCore"]),
    ],
    targets: [
        .target(name: "ClairCore"),
        .testTarget(name: "ClairCoreTests", dependencies: ["ClairCore"]),
    ]
)
