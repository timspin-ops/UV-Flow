// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QuadWrap",
    platforms: [
        .iOS(.v15),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "QuadWrapCore",
            targets: ["QuadWrapCore"]
        )
    ],
    targets: [
        .target(
            name: "QuadWrapCore",
            path: "Sources/QuadWrapCore"
        ),
        .testTarget(
            name: "QuadWrapCoreTests",
            dependencies: ["QuadWrapCore"],
            path: "Tests/QuadWrapCoreTests"
        )
    ]
)
