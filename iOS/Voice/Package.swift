// swift-tools-version: 6.2
import PackageDescription

// The better voice, kept apart so the app builds and tests without it.
let package = Package(
    name: "DiveVoice",
    platforms: [.iOS("27.0"), .macOS("15.0")],
    products: [.library(name: "DiveVoice", targets: ["DiveVoice"])],
    dependencies: [
        // Without its number reader, which brings a second Rust runtime.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["TTS"]),
    ],
    targets: [
        .target(name: "DiveVoice", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
                swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
