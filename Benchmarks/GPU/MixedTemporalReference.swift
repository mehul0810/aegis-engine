import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private let mixedSide = 128
let mixedShifts: [SIMD2<Float>] = [[-0.25, -0.25], [0.25, 0.25], [-0.25, 0.25], [0.25, -0.25]]

struct MixedCapture {
    let color: [SIMD4<Float16>]
    let vectors: [SIMD4<Float>]
    let frame: RegisteredMeshMotionDiagnostic.Frame?
    let resolved: [SIMD4<Float16>]
    let contribution: [UInt16]
    let gpuMilliseconds: Double
    let cpuMilliseconds: Double
}

final class MixedTemporalHarness {
    let renderer: StreetRenderer
    private let probe: RegisteredMeshMotionDiagnostic
    private let targets: StreetOffscreenBindings
    private let resolver: MixedTemporalResolve
    private let readbacks: (color: any MTLBuffer, vectors: any MTLBuffer,
                            resolved: any MTLBuffer, contribution: any MTLBuffer)?
    private let width: Int
    private let height: Int

    init(device: any MTLDevice, layout: StreetLayout, material: StreetFrontageMaterial,
         table: SceneMeshResourceTable, width: Int = mixedSide, height: Int = mixedSide, capture: Bool = true,
         historyPolicy: MixedTemporalResolve.HistoryPolicy = .rotate,
         historyEncoding: RegisteredMeshMotionDiagnostic.SurfaceEncoding = .unpackedReference) throws {
        guard [mixedSide, 1280, 3840].contains(width), (1...2160).contains(height),
              let plan = OffscreenFramePlan(width: width, height: height, maximumBufferBytes: device.maxBufferLength,
                                             budgetBytes: 192 * 1024 * 1024, hdr: true) else { throw RenderError.resources }
        self.width = width
        self.height = height
        if capture {
            let count = width * height
            func buffer(bytes: Int) throws -> any MTLBuffer {
                guard let buffer = device.makeBuffer(length: count * bytes, options: .storageModeShared) else {
                    throw RenderError.resources
                }
                return buffer
            }
            readbacks = try (buffer(bytes: 8), buffer(bytes: 16), buffer(bytes: 8), buffer(bytes: 2))
        } else {
            readbacks = nil
        }
        renderer = try StreetRenderer(device: device, color: ToneMapPass.sceneFormat,
                                      layout: layout, frontageMaterial: material, meshTable: table)
        probe = try RegisteredMeshMotionDiagnostic(device: device, width: width, height: height, encoding: historyEncoding,
                                                    includeStaticProjections: true, validateStaticHistory: true,
                                                    staticHistorySampling: .conservativeSubpixel)
        targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        resolver = try MixedTemporalResolve(device: device, width: width, height: height, policy: historyPolicy)
    }

    func draw(_ scene: BoxSceneSnapshot, shift: SIMD2<Float>, previous: RegisteredMeshMotionDiagnostic.Frame?,
              diagnostic: Bool, resolve: Bool = true) throws -> MixedCapture {
        let start = ProcessInfo.processInfo.systemUptime
        let pass = targets.makeScenePass()
        pass.depthAttachment.storeAction = .store
        guard let command = renderer.queue.makeCommandBuffer(), let primary = targets.radiance else { throw RenderError.resources }
        // Color-only references can use the next target without changing the history role.
        let color = resolver.currentRaw(primary: primary)
        pass.colorAttachments[0].texture = color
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
        if diagnostic && resolve {
            try resolver.encode(primary: primary, motion: probe.texture, shift: shift, useHistory: frame?.hasPreviousFrame == true,
                                command: command)
        }
        if let readbacks {
            guard let copy = command.makeBlitCommandEncoder() else { throw RenderError.resources }
            func read(_ texture: any MTLTexture, _ buffer: any MTLBuffer, bytes: Int) {
                copy.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
                          sourceSize: .init(width: width, height: height, depth: 1), to: buffer,
                          destinationOffset: 0, destinationBytesPerRow: width * bytes,
                          destinationBytesPerImage: width * height * bytes)
            }
            read(color, readbacks.color, bytes: 8)
            if diagnostic { read(probe.texture, readbacks.vectors, bytes: 16) }
            if diagnostic && resolve {
                read(resolver.output, readbacks.resolved, bytes: 8)
                read(resolver.contribution, readbacks.contribution, bytes: 2)
            }
            copy.endEncoding()
        }
        let cpuMilliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw RenderError.badCommand("Mixed temporal GPU command failed") }
        if diagnostic { resolver.completed(producedHistory: resolve) }
        let gpuMilliseconds = (command.gpuEndTime - command.gpuStartTime) * 1000
        let count = width * height
        func array<T>(_ buffer: (any MTLBuffer)?, _ type: T.Type) -> [T] {
            guard let buffer else { return [] }
            let data = buffer.contents().bindMemory(to: type, capacity: count)
            return Array(UnsafeBufferPointer(start: data, count: count))
        }
        return MixedCapture(color: array(readbacks?.color, SIMD4<Float16>.self),
                            vectors: diagnostic ? array(readbacks?.vectors, SIMD4<Float>.self) : [],
                            frame: frame,
                            resolved: diagnostic && resolve ? array(readbacks?.resolved, SIMD4<Float16>.self) : [],
                            contribution: diagnostic && resolve ? array(readbacks?.contribution, UInt16.self) : [],
                            gpuMilliseconds: gpuMilliseconds, cpuMilliseconds: cpuMilliseconds)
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

func mixedFixture(oblique: Bool) throws -> (StreetLayout, StreetFrontageMaterial,
                                                     SceneMeshResourceTable, SceneMeshResourceTable.Handle) {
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
    return (layout, material, table, handle)
}

func mixedSnapshot(handle: SceneMeshResourceTable.Handle, index: Int, oblique: Bool) throws -> BoxSceneSnapshot {
    let wallOffset: Float = oblique ? -1.5 : 0
    let pan = Float(index) * 0.034
    let actor = Float(index - 2) * 0.34
    guard let placement = BoxSceneSnapshot.MeshPlacement(translation: [6, 2.2, actor], resource: handle,
                                                           actorID: .init(rawValue: 1)),
          let scene = BoxSceneSnapshot(eye: [2, 2.2, wallOffset + pan], target: [9, 2.2, pan],
                                        boxes: [], meshPlacements: [placement]) else { throw RenderError.resources }
    return scene
}

private func runMixedTemporalTrial(device: any MTLDevice, oblique: Bool) throws -> Bool {
    let (layout, material, table, handle) = try mixedFixture(oblique: oblique)
    let harness = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table)
    let copied = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table, historyPolicy: .copy)
    let packed = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table,
                                         historyEncoding: .packed)
    var packedPrevious: RegisteredMeshMotionDiagnostic.Frame?
    var exactContribution = 0, packedContribution = 0
    var copiedPrevious: RegisteredMeshMotionDiagnostic.Frame?
    let count = mixedSide * mixedSide
    var previous: MixedCapture?
    var previousErrors: (raw: [SIMD3<Float>], resolved: [SIMD3<Float>], mask: [Bool])?
    var quality = MixedQuality()
    for index in 0..<6 {
        let scene = try mixedSnapshot(handle: handle, index: index, oblique: oblique)
        let shift = mixedShifts[index % mixedShifts.count]
        let capture = try harness.draw(scene, shift: shift, previous: previous?.frame, diagnostic: true)
        let copiedFrame = try copied.draw(scene, shift: shift, previous: copiedPrevious, diagnostic: true)
        copiedPrevious = copiedFrame.frame
        guard copiedFrame.color == capture.color, copiedFrame.vectors == capture.vectors,
              copiedFrame.resolved == capture.resolved, copiedFrame.contribution == capture.contribution else {
            throw RenderError.badCommand("Rotating raw targets changed the temporal reference")
        }
        let packedFrame = try packed.draw(scene, shift: shift, previous: packedPrevious, diagnostic: true)
        packedPrevious = packedFrame.frame
        guard packedFrame.color == capture.color else { throw RenderError.badCommand("Packed history changed scene color") }
        for index in capture.vectors.indices {
            let a = capture.vectors[index], b = packedFrame.vectors[index]
            let contribution = packedFrame.contribution[index]
            guard a.x == b.x, a.y == b.y, a.z == b.z, b.w <= a.w,
                  contribution <= capture.contribution[index],
                  packedFrame.resolved[index] == (contribution == 0 ? capture.color[index] : capture.resolved[index]) else {
                throw RenderError.badCommand("Packed history broadened acceptance or changed the selected color")
            }
            if capture.resolved[index] != capture.color[index] { exactContribution += 1 }
            if packedFrame.resolved[index] != capture.color[index] { packedContribution += 1 }
        }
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
            var expected = raw
            var contributed: UInt16 = 0
            if let previous, vector.z == 1, vector.w == 1 {
                if visibleWall { quality.eligible += 1 }
                if let old = mixedHistoryIndex(offset, shift: shift, at: pixel) {
                    expected = (raw + mixedRGB(previous.color[old])) * 0.5
                    contributed = 1
                }
            }
            let rounded = SIMD4(Float16(expected.x), Float16(expected.y), Float16(expected.z), capture.color[pixel].w)
            guard capture.resolved[pixel] == rounded, capture.contribution[pixel] == contributed else {
                throw RenderError.badCommand("GPU mixed resolve disagreed with the CPU reference at pixel \(pixel), frame \(index)")
            }
            let output = mixedRGB(capture.resolved[pixel])
            if visibleWall && output != raw { quality.used += 1 }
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
            let copiedCut = try copied.draw(scene, shift: shift, previous: nil, diagnostic: true)
            guard copiedCut.resolved == cut.resolved, copiedCut.contribution == cut.contribution,
                  cut.vectors.allSatisfy({ $0 == .zero }), cut.color == capture.color,
                  cut.resolved == cut.color, cut.contribution.allSatisfy({ $0 == 0 }) else {
                throw RenderError.badCommand("Mixed cut changed current-only output")
            }
            let skipped = try harness.draw(scene, shift: shift, previous: cut.frame, diagnostic: true, resolve: false)
            let afterSkip = try harness.draw(scene, shift: shift, previous: skipped.frame, diagnostic: true)
            guard afterSkip.vectors.contains(where: { $0.w == 1 }), afterSkip.resolved == afterSkip.color,
                  afterSkip.contribution.allSatisfy({ $0 == 0 }) else {
                throw RenderError.badCommand("Mixed resolve reused a raw image after a skipped resolve")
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
    print("Copy, rotation, and CPU matched RGBA16Float rounding and contribution at every pixel. Changed contribution \(quality.used) of \(quality.eligible) eligible; revealed \(quality.revealed), altered \(quality.alteredReveal).")
    guard packedContribution * 10 > exactContribution * 9 else {
        throw RenderError.badCommand("Packed mixed history lost too much contribution")
    }
    print("Packed history changed \(packedContribution) of \(exactContribution) exact-reference pixels without adding accepted samples.")
    return convergence < baseline * 0.2 && candidate < baseline && candidateChange < baselineChange && quality.alteredReveal == 0
}

private func checkPackedNearDepth(device: any MTLDevice) throws {
    let (layout, material, table, _) = try mixedFixture(oblique: false)
    guard let scene = BoxSceneSnapshot(eye: [8.5, 2.2, 0], target: [9, 2.2, 0],
                                        boxes: [], meshPlacements: []) else { throw RenderError.resources }
    let exact = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table)
    let packed = try MixedTemporalHarness(device: device, layout: layout, material: material, table: table,
                                          historyEncoding: .packed)
    let a = try exact.draw(scene, shift: .zero, previous: nil, diagnostic: true)
    let b = try packed.draw(scene, shift: .zero, previous: nil, diagnostic: true)
    let exactFrame = try exact.draw(scene, shift: .zero, previous: a.frame, diagnostic: true)
    let packedFrame = try packed.draw(scene, shift: .zero, previous: b.frame, diagnostic: true)
    let center = (mixedSide / 2) * mixedSide + mixedSide / 2
    guard exactFrame.vectors[center].w == 1, packedFrame.vectors[center].z == 1, packedFrame.vectors[center].w == 0,
          packedFrame.color == exactFrame.color else {
        throw RenderError.badCommand("Packed static history accepted a depth outside the supported range")
    }
}

func runMixedTemporalReference() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    print("\(device.name), 128 × 128 linear HDR offscreen, 8 × 8 and 12 × 12 same-frame raster grids.")
    try checkPackedNearDepth(device: device)
    let front = try runMixedTemporalTrial(device: device, oblique: false)
    let holdout = try runMixedTemporalTrial(device: device, oblique: true)
    print(front && holdout ? "Mixed temporal quality gates passed on both fixtures." : "Mixed temporal candidate rejected by one or more quality gates.")
}

func runMixedTemporalGPUReport(compareRotation: Bool = false) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.unavailable }
    let (layout, material, table, handle) = try mixedFixture(oblique: false)
    let warmups = 12, frames = 120
    for (width, height) in [(1280, 720), (3840, 2160)] {
        let bytesPerPixel = RegisteredMeshMotionDiagnostic.SurfaceEncoding.unpackedReference.logicalBytesPerPixel
            + MixedTemporalResolve.bytesPerPixel + 20 // HDR scene bindings, including their unused default readback.
        let logicalBytes = width * height * bytesPerPixel * 2
        let recommended = device.recommendedMaxWorkingSetSize
        guard logicalBytes <= 1200 * 1024 * 1024, recommended == 0 || UInt64(logicalBytes) <= recommended / 4 else {
            throw RenderError.badCommand("Matched mixed resolve targets exceed the offscreen benchmark budget")
        }
        let harnesses = try (0..<2).map { index in
            try MixedTemporalHarness(device: device, layout: layout, material: material, table: table,
                                     width: width, height: height, capture: false,
                                     historyPolicy: compareRotation && index == 1 ? .rotate : .copy)
        }
        var gpu = [[Double]](repeating: [], count: 2)
        var cpu = [[Double]](repeating: [], count: 2)
        var previous = [RegisteredMeshMotionDiagnostic.Frame?](repeating: nil, count: 2)
        for index in 0..<(warmups + frames) {
            let scene = try mixedSnapshot(handle: handle, index: index % 6, oblique: false)
            let shift = mixedShifts[index % mixedShifts.count]
            for variant in index.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                let result = try harnesses[variant].draw(scene, shift: shift, previous: previous[variant],
                                                         diagnostic: true, resolve: compareRotation || variant == 1)
                guard result.gpuMilliseconds > 0 else { throw RenderError.badCommand("Mixed GPU timestamps unavailable") }
                previous[variant] = result.frame
                if index >= warmups {
                    gpu[variant].append(result.gpuMilliseconds)
                    cpu[variant].append(result.cpuMilliseconds)
                }
            }
        }
        print("\(device.name), \(width) × \(height) HDR offscreen. \(warmups) warmup pairs and \(frames) measured alternating pairs.")
        let label = compareRotation ? "Raw history copy → rotating raw targets" : "Motion diagnostics only → GPU resolve plus raw history copy"
        print("\(label). Resolve targets \(width * height * MixedTemporalResolve.bytesPerPixel) logical bytes.")
        for (label, samples) in [("Full GPU command", gpu), ("CPU command and encode", cpu)] {
            guard let before = FrameStatistics(milliseconds: samples[0]),
                  let after = FrameStatistics(milliseconds: samples[1]) else { throw RenderError.resources }
            print(String(format: "%@ p50/p95 ms %.4f/%.4f → %.4f/%.4f", label,
                         before.medianMilliseconds, before.p95Milliseconds, after.medianMilliseconds, after.p95Milliseconds))
        }
    }
}
