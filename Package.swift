// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "IntercomLab",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "intercom-lab", targets: ["LabCLI"]),
        .library(name: "ConversationCore", targets: ["ConversationCore"])
    ],
    targets: [
        .executableTarget(name: "LabCLI", dependencies: ["LabControl"]),
        .target(name: "ConversationCore"),
        .target(name: "LabControl", dependencies: ["RealtimeCore", "ConversationCore"]),
        .target(
            name: "RealtimeCore",
            linkerSettings: [
                .linkedFramework("AudioUnit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio")
            ]
        ),
        .testTarget(name: "LabControlTests", dependencies: ["LabControl", "RealtimeCore", "ConversationCore"]),
    ],
    cLanguageStandard: .c11
)
