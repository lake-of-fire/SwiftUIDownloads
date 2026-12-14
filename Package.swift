// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "SwiftUIDownloads",
    platforms: [.macOS("15.0"), .iOS(.v15)],
    products: [
        .library(
            name: "SwiftUIDownloads",
            type: .static,
            targets: ["SwiftUIDownloads"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "SwiftUIDownloads",
            dependencies: []),
        .testTarget(
            name: "SwiftUIDownloadsTests",
            dependencies: ["SwiftUIDownloads"]),
    ]
)
