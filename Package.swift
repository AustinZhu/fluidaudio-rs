// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "FluidAudioBridge",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "FluidAudioBridge",
            type: .static,
            targets: ["FluidAudioBridge"]
        ),
    ],
    dependencies: [
        // Without the NemoTextProcessing trait: it is a prebuilt Rust static
        // library with its own copy of Rust's standard library, which clashes
        // with the Rust binary this bridge links into.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5",
            traits: ["TTS", "Diarizer"]),
    ],
    targets: [
        .target(
            name: "FluidAudioBridge",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "swift",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
