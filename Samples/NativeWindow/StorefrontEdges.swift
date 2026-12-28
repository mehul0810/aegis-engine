import AegisCore
import AegisMetal
import Metal
import Foundation
import simd

// A narrow foreground railing, separate from the existing leaves and wet pavement.
private func railing() -> SceneMesh? {
    var vertices = [SceneMesh.Vertex]()
    var indices = [UInt16]()
    for i in 0..<32 {
        let x = 0.8 + Float(i) * 0.067
        let base = UInt16(vertices.count)
        for xy: SIMD2<Float> in [[x,0],[x+0.009,0],[x+0.009,1.1],[x,1.1]] {
            vertices.append(.init(position: [xy.x,xy.y,0], normal: [0,0,1]))
        }
        indices += [base,base+1,base+2,base,base+2,base+3]
    }
    return SceneMesh(vertices: vertices, indices: indices, linearColor: [0.05,0.06,0.07])
}

// Difference against a matched knockout isolates one feature from the camera
// motion of the rest of the street. Retain only the last two signed signals.
private struct EdgeSignal {
    var contrast = 0, variation = 0
    private var previous = [Int16](), older = [Int16]()

    mutating func append(_ full: Data, without control: Data) {
        var current = [Int16](repeating: 0, count: full.count)
        for i in current.indices where i % 4 != 3 {
            let delta = Int16(full[i]) - Int16(control[i])
            current[i] = delta
            contrast += Int(abs(delta))
            if !older.isEmpty { variation += Int(abs(delta - 2 * previous[i] + older[i])) }
        }
        older = previous
        previous = current
    }
}

@MainActor
func verifyStorefrontEdges() throws {
    let failure = SnapshotLabSceneError.invalidFixture
    let view = SnapshotLabScene.viewID
    let leaf = WeatherStorefront.leaves
    let width = 640, height = 360
    guard let device = MTLCreateSystemDefaultDevice(),
          let fence = SceneRenderIdentifier(rawValue: 44), let plants = WeatherStorefront.plants(),
          let targetID = SceneRenderIdentifier(rawValue: 45), let bent = WeatherStorefront.plants(windTarget: true),
          let bars = railing(), let budget = SceneSnapshotRendererBudget(maximumMeshes: 6,
              maximumInstances: 5, maximumResourceBytes: 16 << 20, maximumTextures: 32, maximumDrawCalls: 18),
          let orientation = SceneRenderOrientation(xyzw: [Float(sin(-0.065)),0,0,Float(cos(-0.065))])
    else { throw failure }
    let meshes = try WeatherStorefront.meshes(planters: true) + [SceneRenderMesh(identifier: leaf, mesh: plants, vertexTarget: targetID),
                                                   SceneRenderMesh(identifier: targetID, mesh: bent),
                                                   SceneRenderMesh(identifier: fence, mesh: bars)]
    let renderer = try SceneSnapshotRenderer(device: device, spatialResolveMeshes: meshes, budget: budget)
    guard renderer.canResolvePortrait else { throw SceneSnapshotRendererError.unavailable }
    func target(_ format: MTLPixelFormat, scale: Int) throws -> any MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width*scale,
            height: height*scale, mipmapped: false)
        d.storageMode = .private
        d.usage = format == .depth32Float ? .renderTarget : [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: d) else { throw failure }
        return texture
    }
    let source = try target(.bgra8Unorm_srgb, scale: 2)
    let depth = try target(.depth32Float, scale: 2)
    let output = try target(.bgra8Unorm_srgb, scale: 1)
    let readback = try WeatherReadback(device: device, width: width, height: height)
    enum Feature: String, CaseIterable { case leaves, railing, wetFilm, panelReflections }
    typealias Filter = SceneSnapshotRenderer.PortraitResolveFilter
    func render(_ tick: Int, _ filter: Filter, omitting: Feature? = nil, bend: Float = 0) throws -> Data {
        let ids = meshes.map(\.identifier).filter {
            $0 != targetID && !(omitting == .leaves && $0 == leaf || omitting == .railing && $0 == fence)
        }
        guard let eye = WorldPosition(meters: [Double(tick)*0.003,1.6,4.3]),
              let sky = SnapshotLabScene.weatherAtmosphere(8, waterFilm: omitting != .wetFilm),
              let scene = WeatherStorefront.snapshot(viewID: view, aspect: Float(width)/Float(height),
                frame: readback.nextFrameID(), sky: sky, masked: true, night: false, approach: 0,
                rain: nil, panels: omitting != .panelReflections, glazed: false, bounce: true, meshIDs: ids,
                foliageBlend: bend, trackingCamera: SceneCameraPose(position: eye, orientation: orientation)) else { throw failure }
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = source
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = sceneBackground(scene.atmospheres[view], fallback: MTLClearColorMake(0,0,0,1))
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        try renderer.encode(snapshot: scene, viewIdentifier: view, pass: pass, frame: frame)
        try renderer.encodePortraitResolve(source: source, destination: output, filter: filter, frame: frame)
        return try readback.finish(frame, texture: output)
    }
    var box = [Feature: EdgeSignal]()
    for filter: Filter in [.box, .gaussian] {
        var signals = [Feature: EdgeSignal]()
        var initial = Data()
        for tick in 0..<12 {
            try autoreleasepool {
                let full = try render(tick, filter)
                if tick == 0 { initial = full }
                if tick == 0 || tick == 11 {
                    try writeWeatherCaptures([("edges-\(filter)-\(tick)",full)], width: width, height: height)
                }
                for feature in Feature.allCases {
                    let control = try render(tick, filter, omitting: feature)
                    signals[feature, default: EdgeSignal()].append(full, without: control)
                }
            }
        }
        guard try render(0, filter) == initial else { throw failure }
        if filter == .box { box = signals; continue }
        for feature in Feature.allCases {
            guard let old = box[feature], let new = signals[feature], old.variation > 0, old.contrast > 0 else { throw failure }
            print(feature.rawValue, "contrast", old.contrast, new.contrast, "variation", old.variation, new.variation)
            // Dimming a feature alone must not pass the motion check.
            guard new.contrast * 4 >= old.contrast * 3, new.variation < old.variation,
                  Double(new.variation) / Double(new.contrast) < Double(old.variation) / Double(old.contrast)
            else { throw failure }
        }
    }

    // Isolate wind from the camera sweep. Use one coherent gust for
    // the storefront, varying the compliance of its individual blades.
    let patch = try FoliagePatch(seed: 81, firstCell: .zero, width: 1, height: 1,
        mask: [.init(species: 1, densityPermille: 1000)], species: [1], maximumInstances: 1)
    guard let cluster = try patch.instances(retainingPermille: 1000).first,
          plants.vertices.count == 48 * 12, plants.vertices.count == bent.vertices.count else { throw failure }
    for base in stride(from: 0, to: plants.vertices.count, by: 12) {
        let rest = plants.vertices[base].position
        let tip = plants.vertices[base+3].position
        let moved = bent.vertices[base+3].position
        guard rest == bent.vertices[base].position, moved.x > tip.x,
              simd_distance(tip, moved) <= 0.06,
              abs(simd_distance(rest, tip) - simd_distance(rest, moved)) < 0.00001 else { throw failure }
    }
    func gust(_ ms: UInt64, calm: Bool = false) throws -> Data {
        guard let weather = EnvironmentWeather(windXCentimetersPerSecond: calm ? 0 : 1000,
                windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0),
              let delta = cluster.bend(weather: weather, elapsedMilliseconds: ms, maximumMeters: 1)
        else { throw failure }
        return try render(0, .gaussian, bend: delta.x)
    }
    let still = try render(0, .gaussian)
    let start = try gust(0)
    var minimumChanges = Int.max
    var prior = start
    for second in 1...8 {
        let next = try gust(UInt64(second) * 1000)
        var changed = 0
        for i in stride(from: 0, to: next.count, by: 4) {
            for channel in i..<(i+3) where abs(Int(next[channel]) - Int(prior[channel])) >= 3 {
                changed += 1
                break
            }
        }
        minimumChanges = min(minimumChanges, changed)
        guard next != still, changed >= 16 else { throw failure }
        if second == 2 {
            try writeWeatherCaptures([("leaves-calm", still), ("leaves-wind", next)], width: width, height: height)
        }
        prior = next
    }
    guard start != still, prior == start, try gust(8000, calm: true) == still else { throw failure }
    print("wind: 48 pinned blades, 8 distinct adjacent transitions, loop and calm recovery exact, minimum changed pixels", minimumChanges)
}
