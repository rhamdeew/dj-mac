// swift-tools-version: 6.2
import PackageDescription

// Separate from DJKit so that the app does not pull in the MCP SDK and its dependencies.
let package = Package(
    name: "DJAgent",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
        .package(path: "../DJKit"),
    ],
    targets: [
        .executableTarget(name: "djmac-mcp", dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "DJLink", package: "DJKit"),
        ]),
    ]
)
