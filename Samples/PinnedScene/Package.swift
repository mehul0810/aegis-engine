// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PinnedScene",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/mehul0810/aegis-engine.git",
                 revision: "73fcbdeb0341b463a362feda14920c793dd1fc5e")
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
