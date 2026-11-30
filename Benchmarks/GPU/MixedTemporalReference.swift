import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private let mixedSide = 128
private let mixedShifts: [SIMD2<Float>] = [[-0.25, -0.25], [0.25, 0.25], [-0.25, 0.25], [0.25, -0.25]]

private struct MixedCapture {
    let color: [SIMD4<Float16>]
    let vectors: [SIMD4<Float>]
    let frame: RegisteredMeshMotionDiagnostic.Frame?
}

private final class MixedTemporalHarness {
    let renderer: StreetRenderer
    private let probe: RegisteredMeshMotionDiagnostic
    private let targets: StreetOffscreenBindings
    private let vectorReadback: any MTLBuffer
    private let colorReadback: any MTLBuffer

    init(device: any MTLDevice, layout: StreetLayout, material: StreetFrontageMaterial,
         table: SceneMeshResourceTable) throws {
        let side = mixedSide
        guard let plan = OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                            budgetBytes: 1024 * 1024, hdr: true),
              let colors = device.makeBuffer(length: side * side * 8, options: .storageModeShared),
              let vectors = device.makeBuffer(length: side * side * 16, options: .storageModeShared) else {
            throw RenderError.resources
        }
        renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat,
                                      layout: layout, frontageMaterial: material, meshTable: table)
        probe = try RegisteredMeshMotionDiagnostic(device: device, width: side, height: side, encoding: .unpackedReference,
                                                    includeStaticProjections: true, validateStaticHistory: true,
                                                    staticHistorySampling: .conservativeSubpixel)
        targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        colorReadback = colors
        vectorReadback = vectors
    }

    func draw(_ scene: BoxSceneSnapshot, shift: SIMD2<Float>, previous: RegisteredMeshMotionDiagnostic.Frame?,
              diagnostic: Bool) throws -> MixedCapture {
        let side = mixedSide
        let pass = targets.makeScenePass()
        pass.depthAttachment.storeAction = .store
        guard let command = renderer.queue.makeCommandBuffer(), let color = targets.radiance else { throw RenderError.resources }
        let frame: RegisteredMeshMotionDiagnostic.Frame?
        if diagnostic {
            guard let encoded = renderer.encodeRegisteredMeshMotion(snapshot: scene, pass: pass, command: command,
                                                                    diagnostic: probe, previous: previous, rasterShiftPixels: shift) else {
                throw RenderError.badCommand("Mixed temporal diagnostic encode failed")
            }
            frame = encoded
        } else {
            guard renderer.encodeBoxRasterReference(snapshot: scene, pass: pass, command: command, rasterShiftPixels: shift) else {
                throw RenderError.badCommand("Mixed temporal color reference encode failed")
            }
            frame = nil
        }
        guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
        func read(_ texture: any MTLTexture, _ buffer: any MTLBuffer, bytes: Int) {
            copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                      sourceSize: .init(width: side, height: side, depth: 1), to: buffer,
                      destinationOffset: 0, destinationBytesPerRow: side * bytes, destinationBytesPerImage: side * side * bytes)
        }
        read(color, colorReadback, bytes: 8)
        if diagnostic { read(probe.texture, vectorReadback, bytes: 16) }
        copy.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.badCommand("Mixed temporal GPU command failed") }
        let count = side * side
        let colors = colorReadback.contents().bindMemory(to: SIMD4<Float16>.self, capacity: count)
        let vectors = vectorReadback.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        return MixedCapture(color: Array(UnsafeBufferPointer(start: colors, count: count)),
                            vectors: diagnostic ? Array(UnsafeBufferPointer(start: vectors, count: count)) : [], frame: frame)
    }

    func reference(_ scene: BoxSceneSnapshot, grid: Int) throws -> [SIMD3<Float>] {
        let span = Float(grid)
        var mean = [SIMD3<Float>](repeating: .zero, count: mixedSide * mixedSide)
        for y in 0..<grid {
            for x in 0..<grid {
                let shift = SIMD2((Float(x) + 0.5) / span - 0.5, (Float(y) + 0.5) / span - 0.5)
                let color = try draw(scene, shift: shift, previous: nil, diagnostic: false).color
                for index in color.indices { mean[index] += mixedRGB(color[index]) }
            }
        }
        for index in mean.indices { mean[index] /= span * span }
        return mean
    }
}

private func mixedRGB(_ rgba: SIMD4<Float16>) -> SIMD3<Float> {
    SIMD3(Float(rgba.x), Float(rgba.y), Float(rgba.z))
}

private func mixedActorPixel(_ rgb: SIMD3<Float>) -> Bool { rgb.x > rgb.y * 2 + 0.05 }

private func mixedHistoryIndex(_ displacement: SIMD2<Float>, shift: SIMD2<Float>, at pixel: Int) -> Int? {
    let position = SIMD2(Float(pixel % mixedSide), Float(pixel / mixedSide)) + displacement
    let target = position + shift
    let q = SIMD2(floor(target.x + 0.5), floor(target.y + 0.5))
    // Use the exact nearest center checked by the rigid policy. It is
    // also one of the four depth centers checked by the static policy.
    guard q.x == floor(position.x + 0.5), q.y == floor(position.y + 0.5),
          q.x >= 0, q.y >= 0, q.x < Float(mixedSide), q.y < Float(mixedSide) else { return nil }
    let oldOffset = q - target
    guard max(abs(oldOffset.x), abs(oldOffset.y)) < 0.5,
          (oldOffset.x >= 0) != (-shift.x >= 0) || (oldOffset.y >= 0) != (-shift.y >= 0) else { return nil }
    return Int(q.y) * mixedSide + Int(q.x)
}

private struct MixedQuality {
    var total = 0, eligible = 0, used = 0, revealed = 0, alteredReveal = 0, variations = 0
    var rawSquared: Float = 0, resolvedSquared: Float = 0
    var rawChange: Float = 0, resolvedChange: Float = 0
    var convergence: Float = 0
}

private func runMixedTemporalTrial(device: any MTLDevice, oblique: Bool) throws -> Bool {
    var rgba: [UInt8] = []
    for y in 0..<64 {
        for x in 0..<64 {
            let u = oblique ? (x + y / 3) / 4 : x / 4
            let v = oblique ? y / 7 : y / 5
            let level: UInt8 = (u + v).isMultiple(of: 2) ? 230 : 25
            rgba += [level, level, level, 255]
        }
    }
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [Bounds([9, -12], [16, 12])],
                              playerStart: [2, 0], carStart: [-20, 14], goal: [0, -32])
    let vertices: [SIMD3<Float>] = [[0, -0.75, -0.55], [0, 0.75, -0.55], [0, 0.75, 0.55], [0, -0.75, 0.55]]
    let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    guard let texture = SceneMesh.BaseColor(width: 64, height: 64, rgba: rgba),
          let map = SceneMesh.LinearTexture(width: 64, height: 64,
                                              rgba: (0..<(64 * 64)).flatMap { _ in [UInt8(0), 220, 0, 255] }),
          let factors = SceneMesh.MetallicRoughness(metallic: 1, roughness: 1),
          let material = StreetFrontageMaterial(buildingIndex: 0, baseColor: texture, metallicRoughnessMap: map,
                                                 factors: factors, metersPerTile: 2),
          let mesh = SceneMesh(vertices: vertices.map { .init(position: $0, normal: [-1, 0, 0]) },
                               indices: [0, 1, 2, 0, 2, 3], linearColor: [1, 0, 0]),
          let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]) else { throw RenderError.resources }
    let harness = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table)
    let count = mixedSide * mixedSide
    var previous: MixedCapture?
    var previousErrors: (raw: [SIMD3<Float>], resolved: [SIMD3<Float>], mask: [Bool])?
    var quality = MixedQuality()
    for index in 0..<6 {
        let wallOffset: Float = oblique ? -1.5 : 0
        let pan = Float(index) * 0.034
        let actor = Float(index - 2) * 0.34
        guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [6, 2.2, actor], resource: handle,
                                                               actorID: .init(rawValue: 1)),
              let scene = BoxSceneSnapshot(eye: [2, 2.2, wallOffset + pan], target: [9, 2.2, pan],
                                            boxes: [], meshPlacements: [placement]) else { throw RenderError.resources }
        let shift = mixedShifts[index % mixedShifts.count]
        let capture = try harness.draw(scene, shift: shift, previous: previous?.frame, diagnostic: true)
        let control = try harness.draw(scene, shift: shift, previous: nil, diagnostic: false)
        guard capture.color == control.color else { throw RenderError.badCommand("Mixed diagnostic changed the shifted color input") }
        let oracle = try harness.reference(scene, grid: 12)
        let coarseOracle = try harness.reference(scene, grid: 8)
        var rawErrors = [SIMD3<Float>](repeating: .zero, count: count)
        var resolvedErrors = rawErrors
        var mask = [Bool](repeating: false, count: count)
        for pixel in 0..<count {
            let raw = mixedRGB(capture.color[pixel])
            let vector = capture.vectors[pixel]
            let offset = SIMD2(vector.x, vector.y)
            let center = SIMD2(Float(pixel % mixedSide), Float(pixel / mixedSide)) + offset
            let x = Int(floor(center.x + 0.5)), y = Int(floor(center.y + 0.5))
            let visibleWall = !mixedActorPixel(raw) && !mixedActorPixel(oracle[pixel])
            var output = raw
            if let previous, vector.z == 1, vector.w == 1 {
                if visibleWall { quality.eligible += 1 }
                if let old = mixedHistoryIndex(offset, shift: shift, at: pixel) {
                    output = (raw + mixedRGB(previous.color[old])) * 0.5
                    if visibleWall && output != raw { quality.used += 1 }
                }
            }
            if let previous, visibleWall, vector.z == 1, (0..<mixedSide).contains(x), (0..<mixedSide).contains(y),
               mixedActorPixel(mixedRGB(previous.color[y * mixedSide + x])) {
                quality.revealed += 1
                if output != raw { quality.alteredReveal += 1 }
            }
            // Restrict image metrics to the wall region, excluding the actor and floor.
            let row = pixel / mixedSide
            let column = pixel % mixedSide
            guard (24..<102).contains(row), (12..<116).contains(column), visibleWall else { continue }
            mask[pixel] = true
            let baselineError = raw - oracle[pixel], candidateError = output - oracle[pixel]
            let samplingDifference = oracle[pixel] - coarseOracle[pixel]
            rawErrors[pixel] = baselineError
            resolvedErrors[pixel] = candidateError
            quality.total += 1
            quality.rawSquared += simd_length_squared(baselineError)
            quality.resolvedSquared += simd_length_squared(candidateError)
            quality.convergence += simd_length_squared(samplingDifference)
            if let prior = previousErrors, prior.mask[pixel] {
                quality.variations += 1
                quality.rawChange += simd_length_squared(baselineError - prior.raw[pixel])
                quality.resolvedChange += simd_length_squared(candidateError - prior.resolved[pixel])
            }
        }
        if index == 0 {
            guard capture.vectors.allSatisfy({ $0 == .zero }) else { throw RenderError.badCommand("Mixed first frame retained history") }
        }
        previous = capture
        previousErrors = (rawErrors, resolvedErrors, mask)
        if index == 5 {
            let cut = try harness.draw(scene, shift: shift, previous: nil, diagnostic: true)
            guard cut.vectors.allSatisfy({ $0 == .zero }), cut.color == capture.color else {
                throw RenderError.badCommand("Mixed cut changed current-only output")
            }
        }
    }
    guard quality.total > 1000, quality.variations > 1000, quality.used > 0, quality.revealed > 0 else {
        throw RenderError.badCommand("Mixed temporal comparison lacked reference, contribution or reveal samples")
    }
    let baseline = sqrt(quality.rawSquared / Float(quality.total * 3))
    let candidate = sqrt(quality.resolvedSquared / Float(quality.total * 3))
    let convergence = sqrt(quality.convergence / Float(quality.total * 3))
    let baselineChange = sqrt(quality.rawChange / Float(quality.variations * 3))
    let candidateChange = sqrt(quality.resolvedChange / Float(quality.variations * 3))
    let name = oblique ? "Oblique asymmetric holdout" : "Front checker"
    print(String(format: "%@ RMS %.6f → %.6f; screen-space residual change %.6f → %.6f; grid convergence %.6f.",
                 name, baseline, candidate, baselineChange, candidateChange, convergence))
    print("Changed contribution \(quality.used) of \(quality.eligible) eligible; revealed \(quality.revealed), altered \(quality.alteredReveal).")
    return convergence < baseline * 0.2 && candidate < baseline && candidateChange < baselineChange && quality.alteredReveal == 0
}

func runMixedTemporalReference() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    print("\(device.name), 128 × 128 linear HDR offscreen, 8 × 8 and 12 × 12 same-frame raster grids.")
    let front = try runMixedTemporalTrial(device: device, oblique: false)
    let holdout = try runMixedTemporalTrial(device: device, oblique: true)
    print(front && holdout ? "Mixed temporal quality gates passed on both fixtures." : "Mixed temporal candidate rejected by one or more quality gates.")
}
