// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AegisCore", targets: ["AegisCore"]),
        .library(name: "AegisPhysics", targets: ["AegisPhysics"]),
        .library(name: "AegisMetal", targets: ["AegisMetal"]),
        .library(name: "AegisAssets", targets: ["AegisAssets"]),
        .library(name: "AegisPlatform", targets: ["AegisPlatform"]),
        .executable(name: "aegis-demo", targets: ["AegisDemo"]),
        .executable(name: "aegis-benchmark", targets: ["AegisBenchmark"]),
        .executable(name: "aegis-scene", targets: ["AegisSceneCLI"])
    ],
    dependencies: [
        .package(url: "https://github.com/untoldengine/JoltPhysics.git",
                 revision: "31563d34c249147beadee0eb61994dc3b65b57bf")
    ],
    targets: [
        .target(name: "AegisPhysicsBridge", dependencies: [
            .product(name: "JoltPhysics", package: "JoltPhysics")
        ], path: "Sources/Physics/CBridge", cxxSettings: [
            .define("NDEBUG", .when(configuration: .release))
        ]),
        .target(name: "AegisPhysics", dependencies: ["AegisPhysicsBridge"], path: "Sources/Physics/Swift"),
        .testTarget(name: "AegisPhysicsTests", dependencies: ["AegisPhysics"], path: "Tests/Physics"),
        .target(name: "AegisCore", path: "Sources/Core"),
        .target(name: "AegisAssets", dependencies: ["AegisCore"], path: "Sources/Assets",
                resources: [.copy("Scenes")]),
        // A root-relative target keeps the canonical shaders outside the engine source tree.
        // Explicit source and resource paths prevent other subsystems entering this module.
        .target(name: "AegisMetal", dependencies: ["AegisCore"], path: ".",
                exclude: ["Benchmarks", "Documentation", "Examples", "Samples", "Scripts", "Tools", "Tests", "Sources/Core", "Sources/Assets",
                          "Sources/Platform", "Sources/Physics", "Sources/Metal4Support", "VERSION",
                          "AGENTS.md", "ARCHITECTURE.md", "CHANGELOG.md", "CMakeLists.txt",
                          "CAPABILITIES.json", "CONTRIBUTING.md", "GEMINI.md", "PERFORMANCE.md", "README.md",
                          "ROADMAP.md", "SECURITY.md", "TESTING.md"],
                sources: ["Sources/Render"], resources: [.copy("Shaders/Geometry"), .copy("Shaders/PostProcessing"), .copy("Shaders/Compute")]),
        .target(name: "AegisMetal4Support", path: "Sources/Metal4Support", publicHeadersPath: "include"),
        .target(name: "AegisPlatform", dependencies: ["AegisCore", "AegisMetal", "AegisMetal4Support"], path: "Sources/Platform"),
        .executableTarget(name: "AegisDemo", dependencies: ["AegisAssets", "AegisPlatform", "AegisPhysics"],
                          path: "Samples/NativeWindow", resources: [.copy("SectorFixtures"), .copy("HouseFixtures")]),
        .executableTarget(name: "AegisBenchmark", dependencies: ["AegisCore", "AegisMetal", "AegisAssets"],
                          path: "Benchmarks/GPU"),
        .executableTarget(name: "AegisSceneCLI", dependencies: ["AegisCore", "AegisAssets", "AegisMetal"],
                          path: "Tools/SceneDocumentCLI"),
        .testTarget(name: "AegisCoreTests", dependencies: ["AegisCore", "AegisAssets"],
                    path: "Tests", exclude: ["Physics", "Rendering", "Fixtures"], sources: ["Unit", "Security"]),
        .testTarget(name: "AegisRenderTests", dependencies: ["AegisCore", "AegisAssets", "AegisMetal", "AegisPlatform",
                                                            "AegisPhysics"],
                    path: "Tests/Rendering")
    ],
    cxxLanguageStandard: .cxx17
)
