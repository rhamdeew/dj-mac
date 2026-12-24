// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DJKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DJCore", targets: ["DJCore"]),
        .library(name: "DJAudio", targets: ["DJAudio"]),
        .library(name: "DJLibrary", targets: ["DJLibrary"]),
    ],
    targets: [
        .target(name: "DJAudio"),
        .target(name: "DJLibrary"),
        .target(name: "DJCore", dependencies: ["DJAudio", "DJLibrary"]),
        .testTarget(name: "DJKitTests", dependencies: ["DJCore", "DJAudio", "DJLibrary"]),
    ]
)
