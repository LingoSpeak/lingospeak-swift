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
        // For a local runtime build instead, scripts/bootstrap.sh builds it into Frameworks/,
        // which git ignores; point this target back at that path locally, uncommitted.
        .binaryTarget(
            name: "LingoSpeakCore",
            url: "https://pub-17189915983c46f9a0dc3af5bccb7eac.r2.dev/releases/v0.5.2/LingoSpeakCore.xcframework.zip",
            checksum: "35155a9c004b881ad3bc611953b1c888c21f66f6a5769db56ec08f015b285bcb"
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
                // Since the 0.2.91 runtime build the macOS slice no longer bundles
                // ONNX Runtime or sherpa-onnx statically (its link-flags.txt lists
                // them as libraries to bundle); apps embedding the kit on macOS must
                // ship those dylibs. iOS slices are avatar-only and need neither.
                .linkedLibrary("onnxruntime", .when(platforms: [.macOS])),
                .linkedLibrary("sherpa-onnx-c-api", .when(platforms: [.macOS])),
            ]
        ),
        .target(
            name: "LingoSpeakUI",
            dependencies: ["LingoSpeak"]
        ),
        .testTarget(
            name: "LingoSpeakTests",
            dependencies: ["LingoSpeak"]
        ),
    ]
)
