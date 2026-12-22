// swift-tools-version: 6.2.3

import PackageDescription

let package = Package(
    name: "computer-decisions", platforms: [.macOS(.v15)], products: [.library(name: "Decisions", targets: ["Decisions"]), .executable(name: "computer-decisions", targets: ["ComputerDecisions"])],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"), .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5"),
    ],
    targets: [
        .target(
            name: "Decisions",
            dependencies: [.product(name: "MCP", package: "swift-sdk"), .product(name: "ArgumentParser", package: "swift-argument-parser"), .product(name: "TOMLDecoder", package: "TOMLDecoder")]),
        .executableTarget(name: "ComputerDecisions", dependencies: ["Decisions"]), .testTarget(name: "DecisionsTests", dependencies: ["Decisions"]),
    ])
