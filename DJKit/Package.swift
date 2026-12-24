// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DJKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DJCore", targets: ["DJCore", "DJMIDI", "DJRemote"]),
        .library(name: "DJLink", targets: ["DJLink"]),
        .library(name: "DJAudio", targets: ["DJAudio"]),
        .library(name: "DJLibrary", targets: ["DJLibrary"]),
    ],
    targets: [
        .target(name: "DJAudio", resources: [.copy("Resources/separate.py")]),
        .target(name: "DJLibrary"),
        .target(name: "DJCore", dependencies: ["DJAudio", "DJLibrary"]),
        .target(name: "DJMIDI", dependencies: ["DJCore", "DJAudio", "DJLibrary"]),
        .target(name: "DJLink"),
        .target(name: "DJRemote", dependencies: ["DJCore", "DJAudio", "DJLibrary", "DJLink"]),
        .testTarget(name: "DJKitTests", dependencies: ["DJCore", "DJRemote", "DJLink", "DJMIDI", "DJAudio", "DJLibrary"]),
    ]
)
