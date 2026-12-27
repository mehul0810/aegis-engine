import AegisCore
import AegisMetal
import AppKit
import Metal

/// Compare identical light, geometry and fog at each endpoint of the weather cycle.
@MainActor
func verifyWeatherMetal() throws {
    let width = 960, height = 540, stride = width * 4
    let storefront = WeatherStorefront.enabled
    if storefront && ProcessInfo.processInfo.environment["AEGIS_TRACE_STOREFRONT"] == "1" {
        return try verifyTracedStorefront()
    }
    let meshes = try storefront ? WeatherStorefront.meshes() : SnapshotLabScene.makeMeshes(weather: true)
    let limits = try SnapshotLabScene.makeWeatherWorkingSet(storefront: storefront)
    let renderer = try SceneSnapshotRenderer(color: .bgra8Unorm_srgb, meshes: meshes,
        budget: limits.rendererBudget, sharedBudget: limits.sharedBudget)
    let targets = try SceneSnapshotRenderTargetSet(device: renderer.device, colorPixelFormat: .bgra8Unorm_srgb,
                                                   width: width, height: height,
                                                   allocationBudgetBytes: limits.maximumTargetAllocationBytes,
                                                   residencyBudget: limits.targetBudget)
    let sky = try ProceduralSkyPass(device: renderer.device, colorFormat: .bgra8Unorm_srgb)
    guard let skyConfig = ProceduralSkyPass.Configuration(
        forward: [0, -sin(0.13), -cos(0.13)], right: [1, 0, 0], up: [0, cos(0.13), -sin(0.13)],
        verticalFieldOfView: .pi / 3, aspectRatio: Float(width) / Float(height),
        zenith: [0.1, 0.24, 0.45], horizon: [0.55, 0.65, 0.72], ground: [0.2, 0.2, 0.2],
        sunDirection: [0, 1, 0], sunColor: [1, 0.8, 0.6], sunAngularRadius: 0.02)
    else { throw SnapshotLabSceneError.invalidFixture }
    let readback = try WeatherReadback(device: renderer.device, width: width, height: height)

    @MainActor
    func render(_ time: Double, _ film: Bool, skyEnabled: Bool = false,
                masked: Bool = true, night: Bool = false, approach: Double = 0, rainTime: Double? = nil,
                panels: Bool = true, glazed: Bool = true, bounce: Bool = true) throws -> Data {
        let frameID = readback.nextFrameID()
        let aspect = Float(width) / Float(height)
        let snapshot = storefront
            ? SnapshotLabScene.storefrontSnapshot(aspect: aspect, frame: frameID, time: time,
                                                  film: film, masked: masked, night: night, approach: approach, rainTime: rainTime, panels: panels, glazed: glazed, bounce: bounce)
            : SnapshotLabScene.makeSnapshot(aspectRatio: aspect, frameIdentifier: frameID,
                                           elapsedSeconds: time, weather: true, waterFilm: film)
        guard let scene = snapshot else { throw SnapshotLabSceneError.invalidFixture }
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
        return try readback.finish(frame, texture: targets.colorTexture)
    }
    let clear = try render(0, false)
    let control = try render(8, false)
    let storm = try render(8, true)
    guard try render(0, true) == clear, try render(16, true) == clear,
          control != storm, try render(8, true) == storm else { throw SnapshotLabSceneError.invalidFixture }
    var captures = [("clear", clear), ("control", control), ("storm", storm)]
    if storefront {
        let uniform = try render(8, true, masked: false)
        let night = try render(8, true, night: true)
        let direct = try render(8, true, night: true, bounce: false)
        let dryDirect = try render(0, false, bounce: false)
        guard dryDirect != clear, direct != night, try render(8, true, night: true) == night
        else { throw SnapshotLabSceneError.invalidFixture }
        captures += [("direct", direct), ("dryDirect", dryDirect)]
        let open = try render(8, true, night: true, glazed: false)
        var changed = 0
        for y in 160..<240 {
            for x in 0..<width {
                let offset = y * stride + x * 4
                if (0..<3).contains(where: { open[offset+$0] != night[offset+$0] }) {
                    guard x < 360 || x >= 600 else { throw SnapshotLabSceneError.invalidFixture }
                    changed += 1
                }
            }
        }
        guard changed > 5000 else { throw SnapshotLabSceneError.invalidFixture }
        print("Glass pixels changed outside the doorway: \(changed)")
        captures.append(("unglazed", open))
        let point = try render(8, true, night: true, panels: false)
        // The central strip just outside the sill lies under the awning.
        // Further down the frame exposed stones must still catch the lights.
        func changes(_ first: Data, _ second: Data, rows: Range<Int>) -> Int {
            var count = 0
            for y in rows {
                for x in 400..<560 {
                    let offset = y * stride + x * 4
                    if first[offset+2] != second[offset+2] { count += 1 }
                }
            }
            return count
        }
        // Removing the point highlight alone must not satisfy the comparison.
        var brighter = 0
        for y in 380..<height {
            for x in 0..<width {
                let red = y * stride + x * 4 + 2
                if Int(night[red]) - Int(point[red]) >= 4 { brighter += 1 }
            }
        }
        print("Wet panel pixels brighter by at least four red levels: \(brighter)")
        print("Panel vs point, sheltered and exposed:", changes(night, point, rows: 340..<350),
              changes(night, point, rows: 430..<490))
        print("Film vs disabled, uniform and exposed:", changes(storm, control, rows: 340..<350),
              changes(storm, uniform, rows: 340..<350), changes(storm, control, rows: 430..<490))
        guard brighter > 1000, try render(0, true, panels: false) == clear,
              try render(8, false, panels: false) == control,
              changes(night, point, rows: 340..<350) == 0,
              changes(night, point, rows: 430..<490) > 1000,
              changes(storm, control, rows: 340..<350) == 0,
              changes(storm, uniform, rows: 340..<350) > 800,
              changes(storm, control, rows: 430..<490) > 1000,
              try render(0, true, masked: false) == clear, uniform != storm, night != storm,
              try render(8, true, night: true) == night else { throw SnapshotLabSceneError.invalidFixture }
        let sill = try render(8, true, approach: 0.44)
        // Two 14.1 mm steps under fixed lighting, then reverse. Measure encoded
        // RGB only. This detects large pops, not subpixel shimmer or display cadence.
        let middle = try render(8, true, approach: 0.442)
        let near = try render(8, true, approach: 0.444)
        guard try render(8, true, approach: 0.442) == middle,
              try render(8, true, approach: 0.44) == sill else { throw SnapshotLabSceneError.invalidFixture }
        let threshold = try render(8, true, approach: 0.85)
        let inside = try render(8, true, approach: 1)
        func meanChange(_ a: Data, _ b: Data) -> Double {
            var sum = 0
            for pixel in 0..<(width * height) {
                for channel in 0..<3 {
                    let offset = pixel * 4 + channel
                    sum += abs(Int(a[offset]) - Int(b[offset]))
                }
            }
            return Double(sum) / Double(width * height * 3)
        }
        let first = meanChange(sill, middle), second = meanChange(middle, near)
        let cut = meanChange(sill, threshold)
        print("Approach mean RGB change in 8-bit levels, two steps and cut:", first, second, cut)
        let stepRange = 0.05...8.0
        guard stepRange.contains(first), stepRange.contains(second), cut > stepRange.upperBound,
              try render(8, true, approach: 0.444) == near else { throw SnapshotLabSceneError.invalidFixture }
        guard threshold != storm, inside != threshold, sill != threshold, sill != storm,
              try render(8, true, approach: 0.44) == sill,
              try render(8, false, approach: 1) == inside,
              try render(8, true) == storm else { throw SnapshotLabSceneError.invalidFixture }
        let falling = try render(8, true, night: true, rainTime: 0)
        let later = try render(8, true, night: true, rainTime: 1.0/60)
        guard falling != night, falling != later,
              try render(8, true, night: true, rainTime: 0.5) == falling,
              try render(0, true, rainTime: 0.25) == clear,
              try render(8, true, approach: 1, rainTime: 0.25) == inside
        else { throw SnapshotLabSceneError.invalidFixture }
        captures += [("rain", falling), ("rainNext", later)]
        captures += [("point", point), ("uniform", uniform), ("night", night), ("sill", sill), ("threshold", threshold), ("inside", inside)]
    } else {
        let withSky = try render(0, false, skyEnabled: true)
        // This fixed fixture's sphere covers this pixel. The sky must remain behind
        // opaque geometry while changing the uncovered part of the frame.
        let foreground = (260 * width + 430) * 4
        guard withSky != clear,
              withSky[foreground..<(foreground + 4)] == clear[foreground..<(foreground + 4)],
              try render(0, false, skyEnabled: true) == withSky
        else { throw SnapshotLabSceneError.invalidFixture }
    }
    try writeWeatherCaptures(captures, width: width, height: height)
    print("Weather Metal check passed.")
}

@MainActor
func writeWeatherCaptures(_ captures: [(String, Data)], width: Int, height: Int,
                          onWrite: (String, Data) -> Void = { _, _ in }) throws {
    let stride = width * 4
    if let directory = ProcessInfo.processInfo.environment["AEGIS_WEATHER_EVIDENCE_DIR"] {
        for (name, pixels) in captures {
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
            onWrite(name, png)
        }
    }
}

/// The shared buffer stays on the same actor from encoding through completed readback.
@MainActor
final class WeatherReadback {
    private let buffer: any MTLBuffer
    private let width, height, stride: Int
    private var frameID: UInt64 = 0

    init(device: any MTLDevice, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        self.stride = width * 4
        guard let buffer = device.makeBuffer(length: stride * height, options: .storageModeShared)
        else { throw SceneSnapshotRendererError.resourceAllocation }
        self.buffer = buffer
    }

    func nextFrameID() -> UInt64 {
        frameID += 1
        return frameID
    }

    func finish(_ frame: SceneSnapshotFrame, texture: any MTLTexture) throws -> Data {
        try frame.withBlitCommandEncoder { blit in
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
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
}
