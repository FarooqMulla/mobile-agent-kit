// swift-tools-version: 6.0
import PackageDescription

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
            name: "MobileAgentKit"
        ),
        .testTarget(
            name: "MobileAgentKitTests",
            dependencies: ["MobileAgentKit"]
        )
    ]
)
