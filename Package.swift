// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LingoSpeak",
    platforms: [
        .macOS(.v14),
        // Declared for the next release. The binary has no iOS slices yet, so iOS builds fail.
        .iOS(.v17),
    ],
    products: [
        .library(name: "LingoSpeak", targets: ["LingoSpeak"]),
        .library(name: "LingoSpeakUI", targets: ["LingoSpeakUI"]),
    ],
    targets: [
        // The runtime's C library, downloaded from its public mirror (scripts/release.sh);
        // the identical zip is the v0.1.0 GitHub release asset. The mirror URL needs no
        // GitHub authentication, unlike the private release asset.
        // For a local runtime build instead, scripts/bootstrap.sh builds it into Frameworks/,
        // which git ignores; point this target back at that path locally, uncommitted.
        .binaryTarget(
            name: "LingoSpeakCore",
            url: "https://pub-17189915983c46f9a0dc3af5bccb7eac.r2.dev/releases/v0.1.0/LingoSpeakCore.xcframework.zip",
            checksum: "1e5929ec7ed3296f6fdaa5d879ed9cc40c5f51752c2ba4e056b1d64d55080dc2"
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
            dependencies: ["LingoSpeak"]
        ),
    ]
)
