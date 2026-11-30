// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PinnedScene",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/mehul0810/aegis-engine.git",
                 revision: "0ce1a61e49c4c9afbfdf33475e0e42a8dfe691ba")
    ],
    targets: [
        .executableTarget(
            name: "PinnedScene",
            dependencies: [
                .product(name: "AegisAssets", package: "aegis-engine"),
                .product(name: "AegisCore", package: "aegis-engine"),
                .product(name: "AegisMetal", package: "aegis-engine"),
                .product(name: "AegisPlatform", package: "aegis-engine")
            ],
            resources: [.copy("Fixtures")]
        )
    ]
)
