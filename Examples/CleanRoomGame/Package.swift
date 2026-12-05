// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AegisCleanRoomGame",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/mehul0810/aegis-engine.git",
                 revision: "8d216048853ccdd297a8070e0a325c8c10375a82")
    ],
    targets: [
        .executableTarget(
            name: "CleanRoomGame",
            dependencies: [.product(name: "AegisCore", package: "aegis-engine")]
        )
    ]
)
