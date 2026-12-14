// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "devmac",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "DevMacCore", targets: ["DevMacCore"]),
        .executable(name: "devmac", targets: ["devmac"]),
    ],
    targets: [
        .target(
            name: "DevMacCore",
            path: "Sources/DevMacCore"
        ),
        .executableTarget(
            name: "devmac",
            dependencies: ["DevMacCore"],
            path: "Sources/devmac"
        ),
        .testTarget(
            name: "DevMacTests",
            dependencies: ["DevMacCore"],
            path: "Tests/DevMacTests"
        ),
    ]
)
