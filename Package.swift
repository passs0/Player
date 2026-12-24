// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Player",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "Player",
            targets: ["Player"]
        )
    ],
    targets: [
        .target(
            name: "PlayerCore",
            path: "Sources/PlayerCore"
        ),
        .executableTarget(
            name: "Player",
            dependencies: ["PlayerCore"],
            path: "Sources/Player"
        ),
        .testTarget(
            name: "PlayerCoreTests",
            dependencies: ["PlayerCore"],
            path: "Tests/PlayerCoreTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
