// swift-tools-version: 6.2.3
import PackageDescription

let package = Package(
    name: "HomeClaw",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "HomeClawFreshness", targets: ["HomeClawFreshness"]),
        .executable(name: "homeclaw-cli", targets: ["homeclaw-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.0"),
        .package(url: "https://github.com/rensbreur/SwiftTUI.git", branch: "main"),
    ],
    targets: [
        .target(name: "HomeClawFreshness"),
        .executableTarget(
            name: "homeclaw-cli",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "SwiftTUI", package: "SwiftTUI"),
            ],
            exclude: ["Commands/_disabled"]
        ),
        .testTarget(
            name: "homeclaw-cliTests",
            dependencies: ["homeclaw-cli", .product(name: "MCP", package: "swift-sdk")]
        ),
        .testTarget(
            name: "HomeClawFreshnessTests",
            dependencies: ["HomeClawFreshness"]
        ),
    ]
)
