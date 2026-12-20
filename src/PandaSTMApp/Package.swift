// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PandaSTMApp",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "PandaSTMCore",
            targets: ["PandaSTMCore"]
        ),
        .executable(
            name: "PandaSTMApp",
            targets: ["PandaSTMApp"]
        )
    ],
    targets: [
        .target(
            name: "PandaSTMCore",
            path: "Sources/PandaSTMCore"
        ),
        .executableTarget(
            name: "PandaSTMApp",
            dependencies: ["PandaSTMCore"],
            path: "Sources/PandaSTMApp"
        ),
        .testTarget(
            name: "PandaSTMCoreTests",
            dependencies: ["PandaSTMCore", "PandaSTMApp"],
            path: "Tests/PandaSTMCoreTests"
        )
    ]
)
