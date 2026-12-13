import AegisCore
import AegisMetal
import AppKit
import Metal

/// Compare identical light, geometry and fog at each endpoint of the weather cycle.
@MainActor
func verifyWeatherMetal() throws {
    let width = 960, height = 540, stride = width * 4
    let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: SnapshotLabScene.makeMeshes(weather: true))
    let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                   width: width, height: height)
    let sky = try ProceduralSkyPass(device: renderer.device, colorFormat: .bgra8Unorm_srgb)
    guard let skyConfig = ProceduralSkyPass.Configuration(
        forward: [0, -sin(0.13), -cos(0.13)], right: [1, 0, 0], up: [0, cos(0.13), -sin(0.13)],
        verticalFieldOfView: .pi / 3, aspectRatio: Float(width) / Float(height),
        zenith: [0.1, 0.24, 0.45], horizon: [0.55, 0.65, 0.72], ground: [0.2, 0.2, 0.2],
        sunDirection: [0, 1, 0], sunColor: [1, 0.8, 0.6], sunAngularRadius: 0.02)
    else { throw SnapshotLabSceneError.invalidFixture }
    guard let buffer = renderer.device.makeBuffer(length: stride * height, options: .storageModeShared)
    else { throw SceneSnapshotRendererError.resourceAllocation }

    func render(_ time: Double, _ film: Bool, skyEnabled: Bool = false) throws -> Data {
        guard let scene = SnapshotLabScene.makeSnapshot(aspectRatio: Float(width) / Float(height),
            frameIdentifier: 1, elapsedSeconds: time, weather: true, waterFilm: film)
        else { throw SnapshotLabSceneError.invalidFixture }
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let pass = targets.makeRenderPassDescriptor(atmosphere: scene.atmospheres[SnapshotLabScene.viewID],
                                                    fallback: MTLClearColorMake(0, 0, 0, 1))
        if skyEnabled {
            guard try sky.encode(output: targets.colorTexture, configuration: skyConfig, frame: frame)
            else { throw SnapshotLabSceneError.invalidFixture }
            pass.colorAttachments[0].loadAction = .load
        }
        _ = try renderer.encode(snapshot: scene, viewIdentifier: SnapshotLabScene.viewID, renderTargets: targets,
                                pass: pass, frame: frame)
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: targets.colorTexture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: buffer, destinationOffset: 0, destinationBytesPerRow: stride,
                      destinationBytesPerImage: stride * height)
        }
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed else { throw SnapshotLabSceneError.invalidFixture }
        return Data(bytes: buffer.contents(), count: stride * height)
    }
    let clear = try render(0, false)
    let control = try render(8, false)
    let storm = try render(8, true)
    guard try render(0, true) == clear, try render(16, true) == clear,
          control != storm, try render(8, true) == storm else { throw SnapshotLabSceneError.invalidFixture }
    let withSky = try render(0, false, skyEnabled: true)
    // This fixed fixture's sphere covers this pixel. The sky must remain behind
    // opaque geometry while changing the uncovered part of the frame.
    let foreground = (260 * width + 430) * 4
    guard withSky != clear,
          withSky[foreground..<(foreground + 4)] == clear[foreground..<(foreground + 4)],
          try render(0, false, skyEnabled: true) == withSky
    else { throw SnapshotLabSceneError.invalidFixture }
    if let directory = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"] {
        for (name, pixels) in [("clear", clear), ("control", control), ("storm", storm)] {
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: stride, space: space,
                    bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)],
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            else { throw SnapshotLabSceneError.invalidFixture }
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"),
                          options: .withoutOverwriting)
        }
    }
    print("Weather Metal check passed.")
}
