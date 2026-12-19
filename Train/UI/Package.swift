// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AROTrainer",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "AROTrainer",
            path: "Sources/AROTrainer",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
