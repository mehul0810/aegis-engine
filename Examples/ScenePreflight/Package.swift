// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisScenePreflight",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aegis-scene", targets: ["AegisScenePreflight"])
    ],
    dependencies: [
        .package(name: "aegis-engine", path: "../..")
    ],
    targets: [
        .executableTarget(
            name: "AegisScenePreflight",
            dependencies: [
                .product(name: "AegisCore", package: "aegis-engine"),
                .product(name: "AegisAssets", package: "aegis-engine")
            ]
        )
    ]
)
