import AegisCore
import AegisMetal
import Foundation
import Metal

/// Matched linear controls before the shared display transform. No window capture.
@MainActor
func verifyTracedStorefront() throws {
    if ProcessInfo.processInfo.environment["AEGIS_TRACE_4K"] == "1" {
        return try verifyNativeTrace()
    }
    let hd = ProcessInfo.processInfo.environment["AEGIS_TRACE_HD"] == "1"
    let width = hd ? 960 : 480, height = hd ? 540 : 270
    let meshes = try WeatherStorefront.meshes(complete: true)
    guard let device = MTLCreateSystemDefaultDevice(),
          let sky = SnapshotLabScene.weatherAtmosphere(8, waterFilm: true)
    else { throw SnapshotLabSceneError.invalidFixture }
    let renderer = try SceneTraceRenderer(device: device, meshes: meshes, width: width, height: height,
                                          reconstructionScale: hd ? 2 : 1)
    let id = SnapshotLabScene.viewID
    var frame: UInt64 = 0
    var epoch: UInt64 = 0
    typealias Image = SceneTraceRenderer.Result
    func render(_ seed: UInt32, diffuse: Bool = true, reflections: Bool = true,
                approach: Double = 0, night: Bool = false, filtered: Bool = true,
                second: Bool = true, glass: Bool = true, jitter: SIMD2<Float> = .zero) throws -> Image {
        frame += 1
        guard let scene = WeatherStorefront.snapshot(viewID: id, aspect: Float(width)/Float(height),
            frame: frame, sky: sky, masked: true, night: night, approach: approach, rain: nil,
            panels: false, glazed: hd && glass, bounce: false, meshIDs: meshes.map(\.identifier))
        else { throw SnapshotLabSceneError.invalidFixture }
        let image = try renderer.render(scene, viewID: id, cameraCutEpoch: epoch, seed: seed,
                                        jitter: jitter, diffuse: diffuse, reflections: reflections, spatialFilter: filtered,
                                        secondBounce: hd && second, stableReflections: hd, glazing: hd)
        guard image.pixels.allSatisfy({ p in
            p.x.isFinite && p.y.isFinite && p.z.isFinite && min(p.x,p.y,p.z) >= 0 && (1...32).contains(p.w)
        }) else { throw SnapshotLabSceneError.invalidFixture }
        return image
    }

    func delta(_ a: Image, _ b: Image) -> Double {
        var total = 0.0
        for (x,y) in zip(a.pixels,b.pixels) {
            total += abs(Double(x.x)-Double(y.x)) + abs(Double(x.y)-Double(y.y)) + abs(Double(x.z)-Double(y.z))
        }
        return total / Double(a.pixels.count * 3)
    }
    if hd {
        let phases: [SIMD2<Float>] = [[-0.25,-0.25],[0.25,0.25],[0.25,-0.25],[-0.25,0.25]]
        let single = try render(0, second: false, glass: false, jitter: phases[0])
        let indirect = try render(0, glass: false, jitter: phases[0])
        let start = try render(0, jitter: phases[0])
        let count = renderer.outputWidth * renderer.outputHeight
        let extra = delta(single, indirect), pane = delta(indirect, start)
        guard start.pixels.count == 1920 * 1080, extra > 0.0001, pane > 0.0001,
              start.pixels.allSatisfy({ $0.w == 1 }) else { throw SnapshotLabSceneError.invalidFixture }
        var still = start
        for i in 1..<16 {
            still = try render(UInt32(i), jitter: phases[i % 4])
        }
        let reused = still.pixels.filter { $0.w >= 8 }.count
        guard reused > count / 2 else { throw SnapshotLabSceneError.invalidFixture }
        var walk = still
        for i in 1...8 {
            walk = try render(UInt32(i), approach: Double(i)/32, jitter: phases[i % 4])
            guard walk.history == .framesCompatible, walk.pixels.contains(where: { $0.w > 1 }),
                  walk.pixels.contains(where: { $0.w == 1 }) else { throw SnapshotLabSceneError.invalidFixture }
        }
        epoch += 1
        let reset = try render(0, jitter: phases[0])
        guard reset.pixels == start.pixels else { throw SnapshotLabSceneError.invalidFixture }
        let captures = [("oneBounce",single), ("twoBounces",indirect), ("glazed",start),
                        ("reconstructed",still), ("approach",walk)]
        try writeWeatherCaptures(captures.map { ($0.0, traceDisplay($0.1)) },
                                 width: renderer.outputWidth, height: renderer.outputHeight)
        print("Trace 1920x1080 on \(device.name), triangles \(still.triangles), second bounce MAE \(extra), glazing MAE \(pane), histories >=8: \(reused)/\(count), cut matched.")
        return
    }
    let direct = try render(0, diffuse: false, reflections: false)
    let diffuse = try render(0, reflections: false)
    let specular = try render(0, diffuse: false)
    let raw = try render(0, filtered: false)
    let first = try render(0)
    guard first.pixels.allSatisfy({ $0.w == 1 }) else { throw SnapshotLabSceneError.invalidFixture }
    epoch += 1
    let second = try render(1)
    let pair = try render(0)
    var averaged = 0
    for i in pair.pixels.indices where pair.pixels[i].w == 2 {
        let target = (Float(first.pixels[i].x) + Float(second.pixels[i].x)) * 0.5
        guard abs(Float(pair.pixels[i].x) - target) <= max(0.000001, target * 0.001)
        else { throw SnapshotLabSceneError.invalidFixture }
        if first.pixels[i].x != second.pixels[i].x { averaged += 1 }
    }
    guard averaged > 1000 else { throw SnapshotLabSceneError.invalidFixture }
    epoch += 1
    var resolved = try render(1)
    for sample in 2...31 { resolved = try render(UInt32(sample)) }
    let final = try render(32)
    let singleDelta = delta(first, second), accumulatedDelta = delta(resolved, final)
    let reused = final.pixels.filter { $0.w == 32 }.count
    print("Trace \(device.name), triangles \(direct.triangles), diffuse \(delta(direct,diffuse)), specular \(delta(direct,specular)), adjacent MAE \(singleDelta) -> \(accumulatedDelta), full histories \(reused)")
    print("Single-frame MAE against accumulation, raw \(delta(raw,final)), filtered \(delta(first,final))")
    guard delta(first,final) < delta(raw,final) * 0.8,
          delta(direct,diffuse) > 0.001, delta(direct,specular) > 0.001,
          reused > width * height / 2, delta(second,final) > 0.001, accumulatedDelta < singleDelta * 0.1
    else { throw SnapshotLabSceneError.invalidFixture }

    let offsets: [SIMD2<Float>] = [[-0.25,0.125],[0.125,0.25],[0.25,-0.125],[-0.125,-0.25]]
    var moving = final
    for i in 1...12 {
        moving = try render(UInt32(i), approach: Double(i)/20, jitter: offsets[i % 4])
        guard moving.history == .framesCompatible,
              moving.pixels.contains(where: { $0.w > 1 }), moving.pixels.contains(where: { $0.w == 1 })
        else { throw SnapshotLabSceneError.invalidFixture }
    }
    epoch += 1
    let cut = try render(0)
    let relit = try render(0, night: true)
    let restored = try render(0)
    guard cut.pixels == first.pixels, restored.pixels == first.pixels,
          relit.pixels.allSatisfy({ $0.w == 1 }), delta(relit,first) > 0.001
    else { throw SnapshotLabSceneError.invalidFixture }
    epoch += 1
    var inside = try render(0, approach: 1)
    for i in 1...31 { inside = try render(UInt32(i), approach: 1) }
    let captures = [("traceDirect",direct), ("traceDiffuse",diffuse), ("traceReflections",specular),
                    ("traceRaw",raw), ("traceSingle",first), ("traceResolved",final), ("traceMoving",moving),
                    ("traceNight",relit), ("traceInside",inside)]
    try writeWeatherCaptures(captures.map { ($0.0, traceDisplay($0.1)) }, width: width, height: height)
    print("Traced storefront check passed.")
}

func traceDisplay(_ image: SceneTraceRenderer.Result, filmic: Bool = true) -> Data {
    displayHDRPixels(image.pixels, filmic: filmic)
}

func displayHDRPixels(_ pixels: [SIMD4<Float16>], filmic: Bool = true) -> Data {
    func encode(_ value: Float16) -> UInt8 {
        let x = Float(value)
        let y = filmic ? min(1, x * (2.51*x + 0.03) / (x * (2.43*x + 0.59) + 0.14)) : min(1,x)
        let srgb = y <= 0.0031308 ? 12.92*y : 1.055*pow(y, 1/2.4) - 0.055
        return UInt8(clamping: Int((255*srgb).rounded()))
    }
    var bytes = Data(capacity: pixels.count * 4)
    for p in pixels {
        bytes.append(encode(p.z))
        bytes.append(encode(p.y))
        bytes.append(encode(p.x))
        bytes.append(255)
    }
    return bytes
}
