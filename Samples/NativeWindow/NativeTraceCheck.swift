import AegisAssets
import AegisCore
import AegisMetal
import Foundation
import Metal

/// Native raster dimensions throughout. No upscaling or display capture.
@MainActor
func verifyNativeTrace() throws {
    let width = 3840, height = 2160
    let view = SnapshotLabScene.viewID
    let rig = try SkinnedMeshPack.bundledLab()
    let flag = SceneRenderIdentifier(rawValue: 90)!
    var meshes = try WeatherStorefront.meshes(complete: true, detailed: true)
    meshes.append(.init(identifier: flag, mesh: rig.binding.mesh))
    guard let device = MTLCreateSystemDefaultDevice(),
          let sky = SnapshotLabScene.weatherAtmosphere(8, waterFilm: true),
          let position = WorldPosition(meters: [-1.85,2.44,-1.62]),
          let mount = SceneRenderPose(position: position, orientation: .identity, scale: [0.31,0.31,0.31])
    else { throw SnapshotLabSceneError.invalidFixture }
    let renderer = try SceneTraceRenderer(device: device, meshes: meshes, width: width, height: height,
                                          native4K: true, opacity: [WeatherStorefront.panes: 0.12])
    let count = width * height
    func draw(_ frame: UInt64, _ seed: UInt32, _ approach: Double, _ time: Double,
              epoch: UInt64 = 0) throws -> SceneTraceRenderer.Result {
        guard let pose = rig.clip.sample(at: time),
              let scene = WeatherStorefront.snapshot(viewID: view, aspect: Float(width)/Float(height),
                  frame: frame, sky: sky, masked: true, night: false, approach: approach, rain: nil,
                  panels: false, glazed: false, bounce: false, meshIDs: meshes.map(\.identifier), poses: [flag:mount])
        else { throw SnapshotLabSceneError.invalidFixture }
        let cloth = try SceneRenderMesh(identifier: flag, skin: rig.binding, pose: pose)
        let start = ContinuousClock.now
        let result = try renderer.render(scene, viewID: view, cameraCutEpoch: epoch, seed: seed,
            spatialFilter: true, secondBounce: true, stableReflections: true,
            deformedMeshes: [cloth], edgeAntialiasing: true, skinnedHistory: true, denoiseReflections: true)
        print("Native trace frame \(frame) including synchronous readback: \(start.duration(to: .now))")
        guard result.pixels.count == count, result.pixels.allSatisfy({ p in
            p.x.isFinite && p.y.isFinite && p.z.isFinite && min(p.x,p.y,p.z) >= 0 && (1...32).contains(p.w)
        }) else { throw SnapshotLabSceneError.invalidFixture }
        return result
    }

    let initial = try draw(1, 0, 0, 1)
    var image = initial
    for frame in 2...6 { image = try draw(UInt64(frame), UInt32(frame-1), 0, 1) }
    let full = image.pixels.filter { $0.w == 6 }.count
    guard full > count / 2 else { throw SnapshotLabSceneError.invalidFixture }
    var captures = [("exterior", traceDisplay(image))]
    for step in 1...3 {
        image = try draw(UInt64(step+6), UInt32(step), Double(step)/16, 1-Double(step)*0.12)
        guard image.history == .framesCompatible, image.pixels.contains(where: { $0.w > 1 }),
              image.pixels.contains(where: { $0.w == 1 })
        else { throw SnapshotLabSceneError.invalidFixture }
        captures.append(("move\(step)", traceDisplay(image)))
    }
    let reset = try draw(10, 0, 0, 1, epoch: 1)
    guard reset.history == .currentFrameOnly(.cameraCut), reset.pixels == initial.pixels
    else { throw SnapshotLabSceneError.invalidFixture }
    try writeWeatherCaptures(captures, width: width, height: height)
    print("Native 3840x2160 on \(device.name), triangles \(initial.triangles), six samples \(full)/\(count), cut matched.")
}
