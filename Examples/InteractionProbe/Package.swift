// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "InteractionProbe",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/mehul0810/aegis-engine.git",
                 revision: "bec419394b73ea86c1f54e9763eb36337685b374")
    ],
    targets: [
        .executableTarget(name: "InteractionProbe", dependencies: [
            .product(name: "AegisCore", package: "aegis-engine"),
            .product(name: "AegisPhysics", package: "aegis-engine"),
            .product(name: "AegisPlatform", package: "aegis-engine")
        ])
    ]
)
