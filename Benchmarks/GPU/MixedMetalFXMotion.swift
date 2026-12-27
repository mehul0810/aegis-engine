import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX
import simd

private func movingSlats(_ handle: SceneMeshResourceTable.Handle) throws -> SceneMeshResourceTable {
    var vertices = [SceneMesh.Vertex]()
    var indices = [UInt16]()
    for index in 0..<9 {
        let center = Float(index - 4) * 0.19
        let half = Float(35 + 20 * (index % 3)) / 2000
        let base = UInt16(vertices.count)
        let corners: [SIMD3<Float>] = [[0, -0.75, center-half], [0, 0.75, center-half],
                                       [0, 0.75, center+half], [0, -0.75, center+half]]
        vertices += corners.map { .init(position: $0, normal: [-1, 0, 0]) }
        indices += [base, base+1, base+2, base, base+2, base+3]
    }
    guard let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: [1, 0, 0]),
          let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]) else { throw RenderError.resources }
    return table
}

@available(macOS 14.4, *)
private func movingReveals(_ frame: MixedFXCapture, previous: [SIMD4<Float16>], phases: Range<Int>) throws -> [Int] {
    let width = MixedFXHarness.width, height = MixedFXHarness.height
    var pixels = [Int]()
    for i in frame.engineMotion.indices {
        let v = frame.engineMotion[i]
        guard v.z == 1, !mixedFXActor(frame.color[i]) else { continue }
        guard abs(v.x) <= Float(width), abs(v.y) <= Float(height) else {
            throw RenderError.badCommand("Invalid projected wall coordinates")
        }
        let x = Int(floor(Float(i % width) + v.x + 0.5))
        let y = Int(floor(Float(i / width) + v.y + 0.5))
        guard (0..<width).contains(x), (0..<height).contains(y), mixedFXActor(previous[y * width + x]) else { continue }
        guard abs(Float(frame.scalerMotion[i].x)) > 0.1 else {
            throw RenderError.badCommand("Wall motion missing after jitter removal")
        }
        guard pixels.count <= 32_768 - phases.count else { throw RenderError.resources }
        guard frame.reactive[i / width * MixedFXHarness.reactiveStride + i % width] == 255 else {
            throw RenderError.badCommand("Missing moving reveal rejection at input pixel \(i)")
        }
        for phase in phases {
            pixels.append((i / width * 2 + phase / 2) * width * 2 + i % width * 2 + phase % 2)
        }
    }
    guard pixels.count > 100 * phases.count else { throw RenderError.badCommand("Insufficient moving reveals") }
    return pixels
}

func runMixedFXMotion(stratified: Bool, phase: Int = 3, reverse: Bool = false,
                      travel: MixedMotionTravel? = nil, evidenceDirectory: URL? = nil) throws {
    let allPhases = travel != nil
    let combined = reverse || allPhases
    guard (0...3).contains(phase), !combined || (stratified && phase == 3),
          !reverse || !allPhases, evidenceDirectory == nil || allPhases else { throw BenchmarkError.invalidArguments }
    let samples = try evidenceDirectory.map { try MotionSamples(directory: $0) }
    let phases = combined ? 0..<4 : phase..<(phase + 1)
    let cameraMM = travel?.cameraMM ?? (reverse ? -12 : 18)
    let slatMM = travel?.slatMM ?? (reverse ? -45 : 55)
    if allPhases {
        try checkPhaseControls()
        print("Motion phase controls passed. Camera and slat mm per tick", cameraMM, slatMM)
    } else if reverse {
        print("Reverse motion, combined 2×2 blocks in row-major order")
    } else {
        print("Output phase", phase, "of 2×2 in row-major order")
    }
    let pattern: MixedFXPattern = stratified ? .interleaved : .cartesian
    if stratified {
        for grid in [4, 8, 16, 32] {
            guard pattern.coversAxes(grid: grid), MixedFXPattern.reflected.coversAxes(grid: grid),
                  !MixedFXPattern.cartesian.coversAxes(grid: grid) else {
                throw RenderError.badCommand("Moving reference sample pattern control failed")
            }
        }
        print("Interleaved reference with reflected 32×32 control. Cartesian axis control rejected.")
    }
    guard #available(macOS 14.4, *), let device = MTLCreateSystemDefaultDevice(),
          MTLFXTemporalScalerDescriptor.supportsDevice(device) else { throw RenderError.unavailable }
    let (layout, material, _, handle) = try mixedFixture(oblique: true)
    let table = try movingSlats(handle)
    let harness = try MixedFXHarness(device: device, layout: layout, material: material, table: table, localReveal: true)
    let control = try MixedFXAnalyticFootprintControl.run(renderer: harness.renderer)
    let width = MixedFXHarness.width, height = MixedFXHarness.height
    var previous = [SIMD4<Float16>]()
    var passed = 0, assessed = 0
    var phaseDecisions = [MotionVerdict]()
    print("Moving slats, offscreen 640×360 → 1280×720 on", device.name)
    for tick in 0...6 {
        let pan = Float(tick) * (Float(cameraMM) / 1_000)
        let z = Float(2 - abs(tick - 4)) * (Float(slatMM) / 1_000)
        guard let actor = BoxSceneSnapshot.MeshPlacement(translation: [6, 2.2, z], resource: handle,
                                                          actorID: .init(rawValue: 1)),
              let scene = BoxSceneSnapshot(eye: [2, 2.2, pan - 1.5], target: [9, 2.2, pan],
                                            boxes: [], meshPlacements: [actor]) else { throw RenderError.resources }
        let shift = mixedShifts[tick % mixedShifts.count]
        let frame = try harness.draw(scene, shift: shift)
        let delta = tick == 0 ? .zero : mixedShifts[(tick - 1) % mixedShifts.count] - shift
        let paired = try checkMixedFXMotion(frame, delta: delta)
        guard let corrected = frame.resolved else { throw RenderError.resources }
        for image in [frame.color, frame.reconstructed, frame.resetControl, corrected] {
            guard image.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && $0.w.isFinite })
            else { throw RenderError.badCommand("Nonfinite motion output") }
        }
        defer { previous = frame.color }
        guard tick >= 3 else { continue }
        guard paired > 100 else { throw RenderError.badCommand("Insufficient valid motion pairs") }
        let pixels = try movingReveals(frame, previous: previous, phases: phases)
        if combined, !orderedBlocks(pixels, width: width * 2, height: height * 2) {
            throw RenderError.badCommand("Incomplete moving reveal block")
        }
        // Phase masks project to different samples at the small scale-control
        // resolution. Check each before allocating the large reference.
        var controls = [MixedFXReferencePathFootprintControl]()
        for group in 0..<(allPhases ? 5 : 1) {
            let mask = group == 0 ? pixels : stride(from: group - 1, to: pixels.count, by: 4).map { pixels[$0] }
            controls.append(try measureReferencePathFootprint(device: device, layout: layout, material: material,
                                                              table: table, snapshot: scene, revealed: mask))
        }
        let oracle = try MixedFXImageReference(renderer: harness.renderer, width: width * 2, height: height * 2,
                                               inputWidth: width, inputHeight: height, pixels: pixels)
        let matched = controls.map {
            mixedFXScaleControls(scaleMatches: oracle.textureFootprintScale == SIMD2<Float>(repeating: 2),
                                 footprintControl: control, pathControl: $0).0.usable
        }
        if !allPhases, !matched[0] { throw RenderError.badCommand("Moving reference footprint control failed") }

        // Selections index sparse reference arrays. Use pixels[i] to map
        // to frame coordinates. All five groups share the same raster samples.
        var selections = [Array(pixels.indices)]
        if allPhases {
            for i in phases { selections.append(Array(stride(from: i, to: pixels.count, by: 4))) }
        }
        var errors = Array(repeating: MotionErrors(), count: combined ? 5 : 1)
        let sampleBytes = samples == nil ? 0 : pixels.count * 5 * MemoryLayout<SIMD3<Float>>.stride
        let transientBytes = oracle.logicalTransientBytes + sampleBytes
        guard transientBytes <= 32 << 20 else { throw RenderError.resources }
        var reference = try oracle.mean(scene: scene, grid: 4, pattern: pattern)
        var grids = [[SIMD3<Float>]]()
        if samples != nil { grids.append(reference) }
        for grid in [8, 16, 32] {
            let next = try oracle.mean(scene: scene, grid: grid, pattern: pattern)
            for (i, indices) in selections.enumerated() {
                errors[i].refinements.append(oracle.difference(reference, next, selected: indices))
            }
            if samples != nil { grids.append(next) }
            reference = next
        }
        if stratified {
            let reflected = try oracle.mean(scene: scene, grid: 32, pattern: .reflected)
            if samples != nil { grids.append(reflected) }
            for (i, indices) in selections.enumerated() {
                errors[i].reflected = oracle.difference(reference, reflected, selected: indices)
            }
        }
        guard reference.count == pixels.count, grids.allSatisfy({ $0.count == pixels.count }) else {
            throw RenderError.resources
        }
        for (i, pixel) in pixels.enumerated() {
            let target = reference[i]
            let spatial = mixedFXBilinear(frame.color, width: width, height: height, outputPixel: pixel, shift: shift)
            let reset = mixedFXRGB(frame.resetControl[pixel])
            let raw = mixedFXRGB(frame.reconstructed[pixel])
            let candidate = mixedFXRGB(corrected[pixel])
            if let samples, let travel {
                try samples.append(travel: travel, tick: tick, pixel: pixel, width: width * 2,
                                   colors: grids.map { $0[i] } + [spatial, reset, raw, candidate])
            }
            errors[0].add(spatial - target, reset - target, raw - target, candidate - target)
            if combined { errors[i % 4 + 1].add(spatial - target, reset - target, raw - target, candidate - target) }
        }
        let total = errors[0]
        print("Tick", tick, "reveals", pixels.count, mixedFXMaskFingerprint(pixels),
              "4→8→16→32 RMS", total.refinements.map(\.rms), "limit", total.tolerance)
        if stratified { print("Reflected 32×32 RMS", total.reflected.rms, "peak", total.reflected.peak) }
        let verdict = total.verdict(samples: pixels.count, scaleMatches: matched[0], stratified: stratified)
        if allPhases {
            print("Footprint scale", oracle.textureFootprintScale.x, oracle.textureFootprintScale.y,
                  "matched", control.matchedMaximumError, "wrong", control.mismatchedPeakError)
            print("Combined", verdict.rawValue, "path footprint", controls[0].sampleCount, controls[0].error.rms,
                  "reference bytes", transientBytes, "scale matches", matched[0],
                  "RMS", total.outputs.map(\.rms), "peak", total.outputs.map(\.peak),
                  "reference peak", total.refinements[2].peak, "diagnostic GPU ms", frame.gpuMilliseconds)
            for i in phases {
                let part = errors[i + 1], path = controls[i + 1]
                let indices = selections[i + 1]
                let mask = indices.map { pixels[$0] }
                let decision = part.verdict(samples: indices.count, scaleMatches: matched[i + 1], stratified: true)
                phaseDecisions.append(decision)
                print("Position", i, "tick", tick, "count", indices.count, "hash", mixedFXMaskFingerprint(mask),
                      "scale", path.sampleCount, path.error.rms, "matches", matched[i + 1],
                      "refinements", part.refinements.map(\.rms),
                      "reflected", part.reflected.rms, "limit", part.tolerance, "RMS", part.outputs.map(\.rms),
                      "peak", part.outputs.map(\.peak), "reference peak", part.refinements[2].peak, decision.rawValue)
            }
        }
        if verdict == .missing { throw RenderError.badCommand("Missing moving reveal measurements") }
        if verdict == .withheld {
            if !matched[0] {
                print("Reference footprint control failed. Quality withheld.")
            } else if stratified && total.reflected.rms > total.tolerance {
                print("Reference layouts disagree. Quality withheld.")
            } else {
                print("Unconverged reference. Quality withheld.")
            }
            continue
        }
        if reverse {
            for i in phases {
                let error = errors[i + 1]
                print("Phase", i, "current/corrected RMS", error.current.rms, error.corrected.rms,
                      "peak", error.current.peak, error.corrected.peak)
            }
        }
        assessed += 1
        if verdict == .pass { passed += 1 }
        print("Current/reset/raw/corrected RMS", total.outputs.map(\.rms), "peak", total.outputs.map(\.peak),
              "reference peak", total.refinements[2].peak, verdict.rawValue)
    }
    try samples?.publish()
    print("Moving ticks passed", passed, "rejected", assessed - passed, "withheld", 4 - assessed)
    if allPhases {
        func count(_ value: MotionVerdict) -> Int { phaseDecisions.filter { $0 == value }.count }
        let accepted = count(.pass)
        print("Positions passed", accepted, "rejected", count(.reject),
              "withheld", count(.withheld), "missing", count(.missing) + 16 - phaseDecisions.count)
        guard phaseDecisions.count == 16, accepted == 16 else {
            throw RenderError.badCommand("Moving reveal quality passed \(accepted)/16 positions")
        }
    }
    guard passed == 4 else { throw RenderError.badCommand("Moving reveal quality passed \(passed)/4 ticks") }
    print("Moving reveal quality passed 4/4 ticks.")
}
