// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AegisCore", targets: ["AegisCore"]),
        .library(name: "AegisMetal", targets: ["AegisMetal"]),
        .library(name: "AegisAssets", targets: ["AegisAssets"]),
        .library(name: "AegisPlatform", targets: ["AegisPlatform"]),
        .executable(name: "aegis-demo", targets: ["AegisDemo"]),
        .executable(name: "aegis-benchmark", targets: ["AegisBenchmark"])
    ],
    targets: [
        .target(name: "AegisCore", path: "Sources/Core"),
        .target(name: "AegisAssets", dependencies: ["AegisCore"], path: "Sources/Assets",
                resources: [.copy("Scenes")]),
        // A root-relative target keeps the canonical shaders outside the engine source tree.
        // Explicit source and resource paths prevent other subsystems entering this module.
        .target(name: "AegisMetal", dependencies: ["AegisCore"], path: ".",
                exclude: ["Benchmarks", "Documentation", "Examples", "Samples", "Scripts", "Tests", "Sources/Core", "Sources/Assets",
                          "Sources/Platform", "AGENTS.md", "ARCHITECTURE.md", "CHANGELOG.md", "CMakeLists.txt",
                          "CAPABILITIES.json", "CONTRIBUTING.md", "GEMINI.md", "PERFORMANCE.md", "README.md",
                          "ROADMAP.md", "SECURITY.md", "TESTING.md"],
                sources: ["Sources/Render"], resources: [.copy("Shaders/Geometry"), .copy("Shaders/PostProcessing")]),
        .target(name: "AegisPlatform", dependencies: ["AegisCore", "AegisMetal"], path: "Sources/Platform"),
        .executableTarget(name: "AegisDemo", dependencies: ["AegisAssets", "AegisPlatform"],
                          path: "Samples/NativeWindow", resources: [.copy("SectorFixtures")]),
        .executableTarget(name: "AegisBenchmark", dependencies: ["AegisCore", "AegisMetal", "AegisAssets"],
                          path: "Benchmarks/GPU"),
        .testTarget(name: "AegisCoreTests", dependencies: ["AegisCore", "AegisAssets"],
                    path: "Tests", exclude: ["Rendering"], sources: ["Unit", "Security"]),
        .testTarget(name: "AegisRenderTests", dependencies: ["AegisAssets", "AegisMetal", "AegisPlatform"],
                    path: "Tests/Rendering")
    ]
)
