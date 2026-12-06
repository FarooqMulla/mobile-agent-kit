// swift-tools-version: 6.0
import PackageDescription

// Root manifest so the package can be added by URL with Swift Package Manager.
// The sources live in ios/; ios/Package.swift is kept for local development there.

let package = Package(
    name: "MobileAgentKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MobileAgentKit",
            targets: ["MobileAgentKit"]
        )
    ],
    targets: [
        .target(
            name: "MobileAgentKit",
            path: "ios/Sources/MobileAgentKit"
        ),
        .testTarget(
            name: "MobileAgentKitTests",
            dependencies: ["MobileAgentKit"],
            path: "ios/Tests/MobileAgentKitTests"
        )
    ]
)
