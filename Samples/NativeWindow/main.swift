import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Darwin
import Foundation

enum DemoArgumentsError: Error {
    case usage
}

do {
    let layout = try StreetPack.bundledLab()
    var arguments = Array(CommandLine.arguments.dropFirst())[...]
    var smoke = false
    var continuity = false
    var materialLab = false
    var instancedMaterials = false
    var intervalsURL: URL?
    var frameRate: NativeStreetFrameRate = .sixty
    var hasFrameRate = false
    while let argument = arguments.popFirst() {
        switch argument {
        case "--window-smoke" where !smoke:
            smoke = true
        case "--camera-continuity" where !continuity:
            continuity = true
        case "--material-lab" where !materialLab:
            materialLab = true
        case "--instanced-materials" where !instancedMaterials:
            instancedMaterials = true
        case "--fps" where !hasFrameRate:
            guard let value = arguments.popFirst(), let number = Int(value),
                  let parsed = NativeStreetFrameRate(rawValue: number) else { throw DemoArgumentsError.usage }
            frameRate = parsed
            hasFrameRate = true
        case "--record-presentation" where intervalsURL == nil:
            guard let path = arguments.popFirst(), !path.isEmpty, !path.hasPrefix("--") else {
                throw DemoArgumentsError.usage
            }
            intervalsURL = URL(fileURLWithPath: path)
        default:
            throw DemoArgumentsError.usage
        }
    }
    // Original synthetic swatch, not production art. It is decorative and has no collider.
    let decoration: SceneMesh?
    if materialLab {
        let x = layout.playerStart.x + 2.2, z = layout.playerStart.y - 2
        let normal: SIMD3<Float> = [0, 0, 1]
        let vertices = [
            SceneMesh.Vertex(position: [x - 1, 0.3, z], normal: normal, uv: [0, 0]),
            SceneMesh.Vertex(position: [x + 1, 0.3, z], normal: normal, uv: [1, 0]),
            SceneMesh.Vertex(position: [x + 1, 3, z], normal: normal, uv: [1, 1]),
            SceneMesh.Vertex(position: [x - 1, 3, z], normal: normal, uv: [0, 1])
        ]
        guard let color = SceneMesh.BaseColor(width: 2, height: 2,
                                              rgba: [160, 90, 45, 255, 110, 140, 160, 255,
                                                     90, 115, 130, 255, 185, 125, 65, 255]),
              let material = SceneMesh.MetallicRoughness(metallic: 0.7, roughness: 0.45),
              let swatch = SceneMesh(vertices: vertices, indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 1, 1],
                                     baseColor: color, metallicRoughness: material)
        else { throw RenderError.resources }
        decoration = swatch
    } else {
        decoration = nil
    }
    let surfaces: StreetInstancedMaterials? = instancedMaterials ? StreetInstancedMaterials(
        road: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.9)!,
        structures: SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.75)!,
        vehicleBody: SceneMesh.MetallicRoughness(metallic: 0.65, roughness: 0.35)!) : nil
    let camera = continuity ? StreetCameraContinuityOptions(
        proxy: CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17])!,
        anticipation: 6.5, speed: 6) : nil
    let report: (@MainActor (StreetCameraStatus) -> Void)?
    if continuity {
        report = { status in print("Camera status: \(status)") }
    } else {
        report = nil
    }
    if smoke {
        let count = try NativeStreetApp.probeWindow(layout: layout, title: "AEGIS · Presentation Check",
                                                    decoration: decoration, intervalsURL: intervalsURL, frameRate: frameRate,
                                                    cameraContinuity: camera, instancedMaterials: surfaces, cameraStatusChanged: report)
        print("Native AppKit window presented \(count) Metal drawables.")
    } else {
        NativeStreetApp.run(layout: layout, title: "AEGIS Engine Lab", decoration: decoration, intervalsURL: intervalsURL, frameRate: frameRate,
                            cameraContinuity: camera, instancedMaterials: surfaces, cameraStatusChanged: report)
    }
} catch DemoArgumentsError.usage {
    FileHandle.standardError.write(Data("Usage: aegis-demo [--window-smoke] [--material-lab] [--instanced-materials] [--camera-continuity] [--fps 30|60|120] [--record-presentation OUTPUT_FILE]\n".utf8))
    exit(EXIT_FAILURE)
} catch {
    FileHandle.standardError.write(Data("AEGIS demo failed: \(error)\n".utf8))
    exit(EXIT_FAILURE)
}
