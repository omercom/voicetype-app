// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "VoiceTyping",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "VoiceTyping", targets: ["VoiceTyping"]),
        .library(name: "VoiceTypingCore", targets: ["VoiceTypingCore"])
    ],
    dependencies: [],
    targets: [
        .binaryTarget(
            name: "CTinyASR",
            path: "Frameworks/CTinyASR.xcframework"
        ),
        .target(
            name: "CTinyASRBridge",
            dependencies: ["CTinyASR"],
            path: "Sources/CTinyASRBridge",
            publicHeadersPath: "include"
        ),
        .target(
            name: "VoiceTypingCore",
            dependencies: ["CTinyASR", "CTinyASRBridge"],
            path: "Sources/VoiceTypingCore",
            resources: [
                .process("Resources"),
                .copy("MLModels")
            ]
        ),
        .executableTarget(
            name: "VoiceTyping",
            dependencies: ["VoiceTypingCore"],
            path: "Sources/VoiceTyping"
        ),
        .testTarget(
            name: "VoiceTypingTests",
            dependencies: ["VoiceTypingCore"],
            path: "Tests/VoiceTypingTests"
        )
    ]
)
