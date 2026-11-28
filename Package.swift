// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AegisCore", targets: ["AegisCore"]),
        .library(name: "AegisMetal", targets: ["AegisMetal"]),
        .library(name: "AegisAssets", targets: ["AegisAssets"]),
        .executable(name: "aegis-demo", targets: ["AegisDemo"]),
        .executable(name: "aegis-benchmark", targets: ["AegisBenchmark"])
    ],
    targets: [
        .target(name: "AegisCore"),
        .target(name: "AegisAssets", dependencies: ["AegisCore"], resources: [.copy("Scenes")]),
        .target(name: "AegisMetal", dependencies: ["AegisCore"], resources: [.copy("Shaders")]),
        .executableTarget(name: "AegisDemo", dependencies: ["AegisCore", "AegisMetal", "AegisAssets"]),
        .executableTarget(name: "AegisBenchmark", dependencies: ["AegisCore", "AegisMetal", "AegisAssets"]),
        .testTarget(name: "AegisCoreTests", dependencies: ["AegisCore", "AegisAssets"])
    ]
)
