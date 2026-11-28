// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AegisCore", targets: ["AegisCore"]),
        .library(name: "AegisMetal", targets: ["AegisMetal"]),
        .executable(name: "aegis-demo", targets: ["AegisDemo"]),
        .executable(name: "aegis-benchmark", targets: ["AegisBenchmark"])
    ],
    targets: [
        .target(name: "AegisCore"),
        .target(name: "AegisMetal", dependencies: ["AegisCore"], resources: [.copy("Shaders")]),
        .executableTarget(name: "AegisDemo", dependencies: ["AegisCore", "AegisMetal"]),
        .executableTarget(name: "AegisBenchmark", dependencies: ["AegisCore", "AegisMetal"]),
        .testTarget(name: "AegisCoreTests", dependencies: ["AegisCore"])
    ]
)
