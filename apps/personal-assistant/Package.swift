// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PersonalAssistant",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "PersonalAssistant",
            path: "Sources/PersonalAssistant",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PersonalAssistantTests",
            dependencies: ["PersonalAssistant"],
            path: "Tests/PersonalAssistantTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
