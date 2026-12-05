// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PinnedScene",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/mehul0810/aegis-engine.git",
                 revision: "20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194")
    ],
    targets: [
        .target(name: "PinnedSceneGame"),
        .executableTarget(
            name: "PinnedScene",
            dependencies: [
                "PinnedSceneGame",
                .product(name: "AegisAssets", package: "aegis-engine"),
                .product(name: "AegisCore", package: "aegis-engine"),
                .product(name: "AegisMetal", package: "aegis-engine"),
                .product(name: "AegisPlatform", package: "aegis-engine")
            ],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "PinnedSceneGameTests", dependencies: ["PinnedSceneGame"])
    ]
)
