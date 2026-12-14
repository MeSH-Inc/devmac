// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "yolomac",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "YoloMacCore", targets: ["YoloMacCore"]),
        .executable(name: "yolomac", targets: ["yolomac"]),
    ],
    targets: [
        .target(
            name: "YoloMacCore",
            path: "Sources/YoloMacCore"
        ),
        .executableTarget(
            name: "yolomac",
            dependencies: ["YoloMacCore"],
            path: "Sources/yolomac"
        ),
        .testTarget(
            name: "YoloMacTests",
            dependencies: ["YoloMacCore"],
            path: "Tests/YoloMacTests"
        ),
    ]
)
