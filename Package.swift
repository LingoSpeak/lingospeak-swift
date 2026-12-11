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
        // The runtime's C library. scripts/bootstrap.sh builds it into Frameworks/, which git ignores.
        .binaryTarget(
            name: "LingoSpeakCore",
            path: "Frameworks/LingoSpeakCore.xcframework"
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
