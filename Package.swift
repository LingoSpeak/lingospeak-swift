// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LingoSpeak",
    platforms: [
        .macOS(.v14),
        // The binary carries iOS device and simulator slices, avatar-only on iOS; the voice agent remains macOS-only.
        .iOS(.v17),
    ],
    products: [
        .library(name: "LingoSpeak", targets: ["LingoSpeak"]),
        .library(name: "LingoSpeakUI", targets: ["LingoSpeakUI"]),
    ],
    targets: [
        // The runtime's C library, a closed-source binary downloaded from the URL below;
        // SwiftPM verifies its checksum and needs no GitHub authentication for it.
        .binaryTarget(
            name: "LingoSpeakCore",
            url: "https://downloads.lingospeak.ai/releases/v0.7.2/LingoSpeakCore.xcframework.zip",
            checksum: "fa1c5055ec8c81633c3a2452acd21c556a5050a2348d5c03e95c75f02c07c060"
        ),
        .target(
            name: "LingoSpeak",
            dependencies: ["LingoSpeakCore"],
            // What the runtime's static library needs from the system, from the link-flags.txt
            // that scripts/bootstrap.sh writes beside the binary.
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreML"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("Security"),
                .linkedLibrary("c++"),
                .linkedLibrary("iconv"),
                .linkedLibrary("objc"),
            ]
        ),
        .target(
            name: "LingoSpeakUI",
            dependencies: ["LingoSpeak"]
        ),
        .testTarget(
            name: "LingoSpeakTests",
            dependencies: ["LingoSpeak", "LingoSpeakUI"]
        ),
    ]
)
