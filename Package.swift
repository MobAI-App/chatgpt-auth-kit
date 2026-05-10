// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ChatGPTAuthKit",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "ChatGPTAuthKit", targets: ["ChatGPTAuthKit"]),
    ],
    targets: [
        .target(
            name: "ChatGPTAuthKit",
            resources: [.process("Resources")]
        ),
        .testTarget(name: "ChatGPTAuthKitTests", dependencies: ["ChatGPTAuthKit"]),
    ]
)
