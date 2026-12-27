import AegisAssets
import AegisCore
import AegisMetal
import CryptoKit
import Darwin
import Foundation
import Metal
import simd

/// Three fixed, offscreen views of the existing weather scene. The laboratory
/// consumes checked GPU radiance and diffuse SH. No inputs are game assets.
@MainActor
enum StorefrontSpecularCheck {
    static let width = 960, height = 540
    static let cameras = ["street", "threshold", "inside"]
    static let eyeZ: [Double] = [4.3, -1, -2.75]
    static let plate = SceneRenderIdentifier(rawValue: 44)!
    static let halfSize = SIMD2<Float>(0.204, 0.066)
    static let front = SIMD3<Float>(-0.29, 0.71, -4.504)
    static let metal = SIMD3<Float>(0.8, 0.5, 0.2)
    static let viewID = SnapshotLabScene.viewID
    static let field: Float = 1.0472
    static let limit = 256 << 20

    struct Lighting {
        let samples: [SIMD3<Float>]
        let diffuse: SceneDiffuseIrradianceProbe
        let response: SceneSpecularResponse
        let center, radius: SIMD2<Float>
    }

    // This fixed-length lab interchange contains only the measured RGB
    // samples and the matching SH coefficients, no paths or counts.
    private static let channels = SceneSpecularResponse.sampleCount * 3 + SceneDiffuseIrradianceProbe.coefficientCount * 4
    private static let bytes = channels * cameras.count * MemoryLayout<UInt32>.stride

    private static func load(_ path: String, digest: String) throws -> Data {
        guard !path.isEmpty, path.utf8.count <= 4096, digest.utf8.count == 64,
              let data = try? BoundedAssetFile.read(URL(fileURLWithPath: path), maximumBytes: bytes, exactBytes: bytes),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest
        else { throw RenderError.badCommand("Invalid lighting input") }
        return data
    }

    private static func decode(_ data: Data) throws -> [Lighting] {
        guard data.count == bytes else { throw RenderError.badCommand("Invalid lighting input") }
        return try data.withUnsafeBytes { raw -> [Lighting] in
            func channel(_ index: Int) -> Float {
                let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
            func rgb(_ i: Int) -> SIMD3<Float> { [channel(i), channel(i + 1), channel(i + 2)] }
            return try eyeZ.indices.map { index in
                let start = index * channels
                let points = SceneSpecularResponse.sampleCount
                let values = (0..<points).map { rgb(start + 3 * $0) }
                let rows = (0..<SceneDiffuseIrradianceProbe.coefficientCount).map { row in
                    let i = start + points * 3 + 4 * row
                    return SIMD4(rgb(i), channel(i + 3))
                }
                let depth = Float(eyeZ[index]) - front.z
                let center = SIMD2(-front.x, 1.6 - front.y) / depth
                let radius = SIMD2<Float>(0.28, 0.10) / depth
                guard let diffuse = SceneDiffuseIrradianceProbe(coefficients: rows),
                      let response = SceneSpecularResponse(normal: [0, 0, 1], tangent: [1, 0, 0],
                        baseColor: metal, roughness: 0.35, center: center, halfExtent: radius, radiance: values)
                else { throw RenderError.badCommand("Invalid lighting values") }
                return Lighting(samples: values, diffuse: diffuse, response: response, center: center, radius: radius)
            }
        }
    }

    private static func meshes() throws -> [SceneRenderMesh] {
        // Use the raster glazing sheet for these bays. The detailed fixture
        // also carries a triangle copy for the separate traced path.
        var entries = try WeatherStorefront.meshes(complete: true, detailed: true)
            .filter { $0.identifier != WeatherStorefront.panes }
        guard let cube = SnapshotLabScene.makeBox(),
              let dry = SceneMesh.LinearTexture(width: 1, height: 1, rgba: [0, 255, 255, 0]) else {
            throw SnapshotLabSceneError.invalidFixture
        }
        // The full 408 × 132 mm receiver stays at the measured plane. The
        // rolled lip slopes away from it into a dark 12 mm mounting plate.
        typealias V = SIMD3<Float>
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        func box(_ center: V, _ size: V) {
            let start = UInt16(vertices.count)
            vertices += cube.vertices.map {
                SceneMesh.Vertex(position: front + center + $0.position * size, normal: $0.normal)
            }
            indices += cube.indices.map { start + $0 }
        }
        func quad(_ a: V, _ b: V, _ c: V, _ d: V) {
            let start = UInt16(vertices.count)
            let normal = simd_normalize(simd_cross(b - a, c - a))
            vertices += [a, b, c, d].map { SceneMesh.Vertex(position: front + $0, normal: normal) }
            indices += [start, start + 1, start + 2, start, start + 2, start + 3]
        }
        let x = halfSize.x, y = halfSize.y
        let face: [V] = [[-x, -y, 0], [x, -y, 0], [x, y, 0], [-x, y, 0]]
        quad(face[0], face[1], face[2], face[3])
        let rim = face.map { V($0.x.sign == .minus ? -x - 0.006 : x + 0.006,
                               $0.y.sign == .minus ? -y - 0.006 : y + 0.006, -0.01) }
        for i in face.indices {
            let j = (i + 1) % 4
            quad(face[i], rim[i], rim[j], face[j])
        }
        let edge = indices.count
        box([0, 0, -0.016], [0.229, 0.082, 0.006])
        let bolts = indices.count
        for u: Float in [-0.219, 0.219] {
            for v: Float in [-0.047, 0.047] {
                box([u, v, -0.008], [0.005, 0.005, 0.002])
            }
        }
        func material(_ id: UInt16, _ color: V, _ weight: Float, _ roughness: Float) throws -> SceneMesh.Material {
            guard let factors = SceneMesh.MetallicRoughness(metallic: weight, roughness: roughness),
                  let result = SceneMesh.Material(handle: .init(rawValue: id), linearColor: color,
                    metallicRoughness: factors, metallicRoughnessMap: dry)
            else { throw SnapshotLabSceneError.invalidFixture }
            return result
        }
        let materials = try [material(1, metal, 1, 0.35), material(2, [0.07, 0.038, 0.012], 0.7, 0.58),
                             material(3, [0.69, 0.52, 0.22], 0.96, 0.25)]
        guard let brass = SceneMesh.Submesh(indexRange: 0..<edge, material: materials[0].handle),
              let backing = SceneMesh.Submesh(indexRange: edge..<bolts, material: materials[1].handle),
              let screws = SceneMesh.Submesh(indexRange: bolts..<indices.count, material: materials[2].handle),
              let mesh = SceneMesh(vertices: vertices, indices: indices, materials: materials,
                                   submeshes: [brass, backing, screws])
        else { throw SnapshotLabSceneError.invalidFixture }
        entries.append(SceneRenderMesh(identifier: plate, mesh: mesh))
        return entries
    }

    enum Variant {
        case sky, filtered, localOff, diffuseOff, lightUnblocked, dry, unmasked, isolated
        case directOff, unblockedDark, hazeOff, panesOff, pointSources, bounceOff
    }

    static func scene(_ index: Int, _ input: Lighting, _ variant: Variant, frame: UInt64,
                      ids: [SceneRenderIdentifier]) throws -> RenderSceneSnapshot {
        let isolated = variant == .isolated
        let sunOff = isolated || variant == .directOff || variant == .unblockedDark
        let openRoof = isolated || variant == .lightUnblocked || variant == .unblockedDark
        let approach = (eyeZ[0] - eyeZ[index]) / (eyeZ[0] - eyeZ[2])
        let aspect = Float(width) / Float(height)
        guard let storm = SnapshotLabScene.weatherAtmosphere(8, waterFilm: true),
              let source = WeatherStorefront.snapshot(viewID: viewID, aspect: aspect, frame: frame,
                sky: storm, masked: true, night: false, approach: approach, rain: nil,
                panels: variant != .pointSources, glazed: variant != .panesOff,
                bounce: variant != .bounceOff, meshIDs: ids),
              let existing = source.views.first, let air = source.atmospheres[viewID],
              let emitters = source.lightsByView[viewID], !emitters.isEmpty,
              let lights = SceneLocalLightSet(emitters.map(\.light)),
              let sun = existing.directionalLight,
              let dark = SceneRenderDirectionalLight(directionTowardLight: sun.directionTowardLight,
                linearColor: sun.linearColor, intensity: 0),
              let base = SceneRenderView(identifier: viewID, previousCameraPose: existing.previousCameraPose,
                currentCameraPose: existing.currentCameraPose, projection: existing.projection,
                worldOrigin: existing.worldOrigin, maximumAxisOffsetMeters: existing.maximumAxisOffsetMeters,
                directionalLight: sunOff ? dark : sun,
                diffuseIrradianceProbe: isolated || variant == .diffuseOff ? nil : input.diffuse),
              let zenith = input.diffuse.diffuseRadiance(normal: [0, 1, 0]),
              let ground = input.diffuse.diffuseRadiance(normal: [0, -1, 0]),
              let sky = SceneAtmosphere.Skylight(zenith: zenith, ground: ground),
              let atmosphere = SceneAtmosphere(linearHazeColor: air.linearHazeColor,
                extinctionPerMeter: variant == .hazeOff ? 0 : air.extinctionPerMeter,
                wetness: variant == .dry ? 0 : air.wetness,
                reflectsWetSurfaces: true, usesHazeBackground: true, usesWetnessMask: variant != .unmasked, skylight: sky),
              let roof = WeatherStorefront.roofBlockers,
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: ids.count,
                                                      maximumLogicalBytes: 65536)
        else { throw RenderError.badCommand("Storefront lighting configuration") }
        let view = base.withSpecularResponse(variant == .sky ? nil : input.response)
        let receivers = isolated ? source.instances.filter { $0.meshIdentifier == plate } : source.instances
        guard let value = RenderSceneSnapshot(frameIdentifier: frame, interpolationAlpha: 1,
            views: [view], instances: receivers, budget: budget,
            localLights: isolated || variant == .localOff ? nil : lights,
            atmospheres: isolated ? [:] : [viewID: atmosphere], rain: nil,
            glazing: isolated ? nil : source.glazing, bouncePanels: isolated ? [] : source.bouncePanels,
            sunBlockers: openRoof ? [] : roof)
        else { throw RenderError.badCommand("Storefront snapshot") }
        return value
    }

    static func run(path: String, digest: String) async throws {
        let payload = try load(path, digest: digest)
        let lighting = try decode(payload)
        guard let device = MTLCreateSystemDefaultDevice(),
              let limits = ResourceResidencyBudgetLimits(maximumDecodePeakEstimatedBytes: 0,
                  maximumStagingEstimatedBytes: 64 << 20, maximumResidentEstimatedBytes: limit,
                  maximumInFlightRetirementEstimatedBytes: 0, maximumTotalEstimatedBytes: limit,
                  maximumTotalLogicalBytes: limit, maximumLiveLeaseCount: 32)
        else { throw RenderError.unavailable }
        let ledger = ResourceResidencyBudget(limits: limits)
        var report = try autoreleasepool {
            try measure(lighting, payload: payload, device: device, ledger: ledger)
        }
        guard let end = try await ledger.waitForDrain(timeout: .seconds(2)),
              end.currentEstimatedByteCount == 0, end.currentLogicalByteCount == 0,
              end.liveLeaseCount == 0 else { throw RenderError.badCommand("Lighting resources still retained") }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw RenderError.resources }
        report["device"] = device.name
        report["inputSHA256"] = digest
        report["width"] = width
        report["height"] = height
        report["peakEstimatedBytes"] = end.peakEstimatedByteCount
        report["peakLogicalBytes"] = end.peakLogicalByteCount
        report["peakStagingBytes"] = end.staging.peakEstimatedByteCount
        report["liveLeases"] = end.liveLeaseCount
        report["peakRSSBytes"] = usage.ru_maxrss
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }

    private static func measure(_ initial: [Lighting], payload: Data, device: any MTLDevice,
                                ledger: ResourceResidencyBudget) throws -> [String: Any] {
        var lighting = initial
        let pixels = width * height
        // Keep one SDR output, a linear readback buffer and at most 16 SDR
        // images including controls. Reserve room for the CPU mesh source
        // and for capture conversion separately from GPU scene uploads.
        let retainedBytes = pixels * (4 + 8 + 16 * 4) + (64 << 20)
        guard let charge = ResourceResidencyEstimate(logicalByteCount: retainedBytes,
            estimatedByteCount: retainedBytes + (2 << 20)) else { throw RenderError.resources }
        let lease = try ledger.admit(charge, to: .resident)
        defer { withExtendedLifetime(lease) {} }
        let entries = try meshes()
        let ids = entries.map(\.identifier)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ToneMapPass.outputFormat,
            width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let output = device.makeTexture(descriptor: descriptor),
              let readback = device.makeBuffer(length: pixels * 8, options: .storageModeShared),
              output.allocatedSize + readback.allocatedSize <= pixels * 12 + (2 << 20),
              let budget = SceneSnapshotRendererBudget(maximumMeshes: ids.count, maximumInstances: ids.count,
                  maximumResourceBytes: 48 << 20, maximumTextures: 96, maximumDrawCalls: 64,
                  maximumRainStreaks: 0, allowsGlazing: true),
              let locked = ToneMapPass.Exposure(stops: 0), let darker = ToneMapPass.Exposure(stops: -1)
        else { throw RenderError.resources }
        let renderer = try SceneSnapshotRenderer(device: device, color: ToneMapPass.sceneFormat, meshes: entries,
            budget: budget.chargingUploadStaging(), sharedBudget: ledger)
        guard renderer.shaderLibrarySelection == .source else {
            throw RenderError.badCommand("Unexpected shader selection")
        }
        let fixed = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 33.33, style: .pbrNeutral(exposure: locked))
        let dim = try AdaptiveSceneResolution(renderer: renderer, ledger: ledger,
            budgetMilliseconds: 33.33, style: .pbrNeutral(exposure: darker))
        let residency = try SceneSnapshotRenderTargetResidencyBudget(maximumByteCount: 32 << 20, sharedBudget: ledger)
        let hdr = try SceneSnapshotRenderTargetSet(device: device, colorPixelFormat: ToneMapPass.sceneFormat,
            width: width, height: height, allocationBudgetBytes: 32 << 20, residencyBudget: residency)
        let extent = SIMD2(width, height)
        var serial: UInt64 = 0
        var peakMetal = device.currentAllocatedSize

        @MainActor
        func draw(_ index: Int, _ variant: Variant, dimmer: Bool = false, linear: Bool = false) throws
            -> (cpu: Double, gpu: Double, wall: Double) {
            try autoreleasepool {
                serial += 1
                let start = ProcessInfo.processInfo.systemUptime
                let snapshot = try scene(index, lighting[index], variant, frame: serial, ids: ids)
                let frame = try renderer.beginFrame()
                defer { frame.abandon() }
                if linear {
                    let pass = hdr.makeRenderPassDescriptor(atmosphere: snapshot.atmospheres[viewID],
                                                            fallback: MTLClearColorMake(0, 0, 0, 1))
                    _ = try renderer.encode(snapshot: snapshot, viewIdentifier: viewID, renderTargets: hdr,
                                            pass: pass, frame: frame)
                    try frame.withBlitCommandEncoder { blit in
                        blit.copy(from: hdr.colorTexture, sourceSlice: 0, sourceLevel: 0,
                            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                            sourceSize: MTLSize(width: width, height: height, depth: 1),
                            to: readback, destinationOffset: 0, destinationBytesPerRow: width * 8,
                            destinationBytesPerImage: pixels * 8)
                    }
                } else {
                    let path = dimmer ? dim : fixed
                    let decision = try path.encode(snapshot: snapshot, viewIdentifier: viewID,
                                                 output: output, frame: frame, spatialEnabled: false)
                    guard decision.input == extent, decision.output == extent, decision.mode == .unavailable,
                          decision.rejectedReplacement == nil else { throw RenderError.badCommand("Unexpected scaling") }
                }
                try frame.submit()
                let submit = ProcessInfo.processInfo.systemUptime
                try frame.waitUntilCompleted()
                let end = ProcessInfo.processInfo.systemUptime
                guard frame.status == .completed, frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime
                else { throw RenderError.badCommand("Storefront command did not complete") }
                peakMetal = max(peakMetal, device.currentAllocatedSize)
                return ((submit - start) * 1_000, (frame.gpuEndTime - frame.gpuStartTime) * 1_000,
                        (end - start) * 1_000)
            }
        }

        @MainActor
        func capture(_ index: Int, _ variant: Variant, dimmer: Bool = false) throws -> Data {
            _ = try draw(index, variant, dimmer: dimmer)
            var data = Data(count: pixels * 4)
            data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                output.getBytes(raw.baseAddress!, bytesPerRow: width * 4,
                                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return data
        }

        var pairs = [(String, Data)]()
        var views = [[String: Any]]()
        for (index, name) in cameras.enumerated() {
            let baseline = try capture(index, .sky)
            let filtered = try capture(index, .filtered)
            pairs.append((name + "-sky", baseline))
            pairs.append((name + "-filtered", filtered))
            var row = try compare(baseline, filtered, at: index)
            row["camera"] = name
            row["dimmer"] = difference(filtered, try capture(index, .filtered, dimmer: true))
            for (key, variant) in [("local", Variant.localOff), ("diffuse", .diffuseOff),
                                   ("shadow", .lightUnblocked), ("wet", .dry), ("unmasked", .unmasked)] {
                let control = try capture(index, variant)
                row[key] = difference(filtered, control)
                if variant == .lightUnblocked {
                    let dark = try capture(index, .unblockedDark)
                    row["sunOpen"] = difference(control, dark)
                    row["doorOpen"] = doorDifference(control, dark, index)
                }
            }
            for variant in [Variant.sky, .filtered, .isolated] {
                _ = try draw(index, variant, linear: true)
                let result = try validateLinear(readback, at: index, input: lighting[index],
                                                isolated: variant == .isolated)
                if variant == .isolated {
                    row["linearPixels"] = result.pixels
                    row["maximumLinearError"] = result.error
                    row["maximumLinearFraction"] = result.fraction
                }
            }
            var samples = [[[Double]]](repeating: [], count: 2)
            for iteration in 0..<66 {
                for lane in [iteration % 2, 1 - iteration % 2] {
                    let result = try draw(index, lane == 0 ? .sky : .filtered)
                    if iteration >= 6 { samples[lane].append([result.cpu, result.gpu, result.wall]) }
                }
            }
            row["baselineMS"] = samples[0]
            row["filteredMS"] = samples[1]
            views.append(row)
        }
        // Change an earlier valid sample, then corrupt the final SH padding
        // lane. A streaming overwrite could leak the first edit on rejection.
        var replacement = payload
        let red = replacement.startIndex + (SceneSpecularResponse.sampleCount / 2) * 3 * 4
        let end = replacement.endIndex
        guard red + 4 <= end - 4 else { throw RenderError.badCommand("Unexpected light grid") }
        replacement.replaceSubrange(red..<(red + 4), with: [0, 0, 128, 65]) // center R = 16
        replacement.replaceSubrange((end - 4)..<end, with: [0, 0, 128, 63]) // padding = 1
        do {
            lighting = try decode(replacement)
            throw RenderError.badCommand("Accepted a corrupt lighting replacement")
        } catch RenderError.badCommand("Invalid lighting values") {
            guard lighting.map(\.response) == initial.map(\.response),
                  lighting.map(\.diffuse) == initial.map(\.diffuse)
            else { throw RenderError.badCommand("Partial lighting replacement") }
        }
        for index in cameras.indices.reversed() {
            guard try capture(index, .filtered) == pairs[2 * index + 1].1,
                  try capture(index, .sky) == pairs[2 * index].1 else {
                throw RenderError.badCommand("Returning to the same light field changed a frame")
            }
        }
        lighting = try decode(payload)
        guard try capture(0, .filtered) == pairs[1].1 else {
            throw RenderError.badCommand("Valid replacement changed the first light field")
        }
        // Keep the single-variable optical controls outside the timed pairs.
        for i in cameras.indices {
            let filtered = pairs[2 * i + 1].1
            let dark = try capture(i, .directOff)
            let protected = try protectedPixels(filtered, dark, at: i)
            guard doorDifference(filtered, dark, i) == 0, i == 0 || filtered == dark else {
                throw RenderError.badCommand("Sunlight leaked through the roof")
            }
            let exposedRows = (0..<height).filter { y in
                let start = 4 * width * y
                let row = start..<(start + 4 * width)
                return filtered[row] != dark[row]
            }
            views[i]["sunRows"] = exposedRows
            views[i]["sun"] = difference(filtered, dark)
            views[i]["protectedPixels"] = protected
            for (key, variant) in [("haze", Variant.hazeOff), ("glass", .panesOff),
                                   ("panel", .pointSources), ("bounce", .bounceOff)] {
                views[i][key] = difference(filtered, try capture(i, variant))
            }
        }
        var images = [String: String]()
        try writeWeatherCaptures(pairs, width: width, height: height) { name, png in
            images[name + ".png"] = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        }
        return ["views": views, "imageSHA256": images, "peakSampledMetalBytes": peakMetal, "frames": serial,
                "shader": "source", "meshCount": entries.count, "rendererBytes": renderer.logicalResourceByteCount,
                "rejectedReplacement": true, "recoveredReplacement": true]
    }

    // Inverse pinhole projection onto the front plane. This is independent
    // of the Metal interpolator and keeps the test in world metres.
    private static func point(_ pixel: Int, _ index: Int) -> SIMD2<Float> {
        let scale = 2 * tan(field / 2) / Float(height)
        let u = (Float(pixel % width) + 0.5 - Float(width) / 2) * scale
        let v = (Float(height) / 2 - Float(pixel / width) - 0.5) * scale
        let s = sin(Float(0.13)), c = cos(Float(0.13))
        let depth = Float(eyeZ[index]) - front.z
        let t = depth / (c + v * s)
        return [u * t - front.x, 1.6 + (v * c - s) * t - front.y]
    }

    // Stay one pixel inside the measured front face.
    private static func insideFace(_ hit: SIMD2<Float>, _ index: Int) -> Bool {
        let margin = (Float(eyeZ[index]) - front.z) * 2 * tan(field / 2) / Float(height)
        return abs(hit.x) < halfSize.x - margin && abs(hit.y) < halfSize.y - margin
    }

    private static func validateLinear(_ buffer: any MTLBuffer, at index: Int, input: Lighting,
                                       isolated: Bool) throws -> (pixels: Int, error: Float, fraction: Float) {
        let data = buffer.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
        let depth = Float(eyeZ[index]) - front.z
        var count = 0
        var worst: Float = 0, fraction: Float = 0
        for i in 0..<(width * height) {
            let p = SIMD4<Float>(data[i])
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite, min(p.x, p.y, p.z) >= 0, p.w == 1
            else { throw RenderError.badCommand("Nonfinite or invalid linear pixel") }
            guard isolated else { continue }
            let hit = point(i, index)
            guard insideFace(hit, index) else { continue }
            let uv = (-hit / depth) / input.radius
            let cell = (uv + 1) * 2
            let x = Int(cell.x), y = Int(cell.y)
            guard x >= 0, x < 4, y >= 0, y < 4 else { throw RenderError.badCommand("Invalid cell") }
            let j = 5 * y + x
            let a = input.samples
            let tx = cell.x - Float(x), ty = cell.y - Float(y)
            let top = a[j] * (1 - tx) + a[j + 1] * tx
            let bottom = a[j + 5] * (1 - tx) + a[j + 6] * tx
            let expected = top * (1 - ty) + bottom * ty
            for k in 0..<3 {
                let error = abs(p[k] - expected[k])
                let limit = max(0.01, expected[k] * 0.03)
                guard error <= limit else {
                    throw RenderError.badCommand("Metal response differs from the CPU grid at \(cameras[index]) pixel \(i)")
                }
                worst = max(worst, error)
                fraction = max(fraction, error / limit)
            }
            count += 1
        }
        guard !isolated || count >= 32 else { throw RenderError.badCommand("Too few linear receiver pixels") }
        return (count, worst, fraction)
    }

    // A 3x3 patch of oak below the plate, centered on the projection of
    // (-0.29, 0.45, -4.526). It sees the sun only when the roof is removed.
    private static func doorDifference(_ a: Data, _ b: Data, _ index: Int) -> Int {
        let (x, y) = [(464, 269), (442, 357), (408, 492)][index]
        var count = 0
        for row in (y - 1)...(y + 1) {
            for column in (x - 1)...(x + 1) {
                let i = 4 * (row * width + column)
                if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] { count += 1 }
            }
        }
        return count
    }

    private static func protectedPixels(_ a: Data, _ b: Data, at index: Int) throws -> Int {
        var count = 0
        for pixel in 0..<(width * height) where insideFace(point(pixel, index), index) {
            let i = pixel * 4
            guard a[i..<(i + 4)] == b[i..<(i + 4)] else {
                throw RenderError.badCommand("Sunlight reached a covered metal pixel")
            }
            count += 1
        }
        return count
    }

    private static func difference(_ a: Data, _ b: Data) -> Int {
        stride(from: 0, to: a.count, by: 4).reduce(0) { count, i in
            count + (a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] ? 1 : 0)
        }
    }

    private static func compare(_ a: Data, _ b: Data, at index: Int) throws -> [String: Any] {
        let allowance = 4 * (Float(eyeZ[index]) - front.z) * tan(field / 2) / Float(height)
        var changed = 0, saturated = 0, peak = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            guard a[i + 3] == 255, b[i + 3] == 255 else { throw RenderError.badCommand("Incomplete SDR output") }
            let delta = max(abs(Int(a[i]) - Int(b[i])), abs(Int(a[i + 1]) - Int(b[i + 1])),
                            abs(Int(a[i + 2]) - Int(b[i + 2])))
            if delta == 0 { continue }
            let hit = point(i / 4, index)
            guard abs(hit.x) <= halfSize.x + allowance, abs(hit.y) <= halfSize.y + allowance else {
                throw RenderError.badCommand("Specular change outside receiver at \(cameras[index]) pixel \(i / 4)")
            }
            if delta >= 2 {
                changed += 1
                if min(b[i], b[i + 1], b[i + 2]) == 255 { saturated += 1 }
                peak = max(peak, delta)
            }
        }
        guard changed >= 32, saturated * 100 <= changed else {
            throw RenderError.badCommand("\(cameras[index]) receiver pixels \(changed), white \(saturated)")
        }
        return ["changed": changed, "white": saturated, "maximumCodeChange": peak,
                "skyDigest": SHA256.hash(data: a).map { String(format: "%02x", $0) }.joined(),
                "filteredDigest": SHA256.hash(data: b).map { String(format: "%02x", $0) }.joined()]
    }
}
