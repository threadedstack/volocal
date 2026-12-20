// swift-tools-version: 6.0
// Vendored mattt/llama.swift 2.10549.0 (rev 716419d). The only change: llama-cpp is a local xcframework
// that adds an iOS Simulator slice (built from llama.cpp tag b10549) next to the OFFICIAL, byte-identical
// ios-arm64 and macOS slices from llama-b10549-xcframework.zip (sha256 636709d4...). It lets the
// sim-tagged checks build for the Simulator. `llama.xcframework` is a symlink into
// ~/Library/Caches/volocal; scripts/llama-xcframework.sh (re)creates it.
import PackageDescription

let package = Package(
    name: "llama.swift",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
        .tvOS(.v16),
        .watchOS(.v9),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "LlamaSwift", targets: ["LlamaSwift"])
    ],
    targets: [
        .binaryTarget(name: "llama-cpp", path: "llama.xcframework"),
        .target(name: "LlamaSwift", dependencies: ["llama-cpp"], path: "Sources/LlamaSwift"),
    ]
)
