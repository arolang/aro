// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AROTrainer",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "AROTrainer",
            path: "Sources/AROTrainer"
        )
    ]
)
