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

func runMixedFXMotion(stratified: Bool, phase: Int = 3, reverse: Bool = false) throws {
    guard (0...3).contains(phase), !reverse || (stratified && phase == 3) else { throw BenchmarkError.invalidArguments }
    let phases = reverse ? 0..<4 : phase..<(phase + 1)
    if reverse {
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
    print("Moving slats, offscreen 640×360 → 1280×720 on", device.name)
    for tick in 0...6 {
        let pan = Float(tick) * (reverse ? -0.012 : 0.018)
        let z = Float(2 - abs(tick - 4)) * (reverse ? -0.045 : 0.055)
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
        let path = try measureReferencePathFootprint(device: device, layout: layout, material: material,
                                                     table: table, snapshot: scene, revealed: pixels)
        let oracle = try MixedFXImageReference(renderer: harness.renderer, width: width * 2, height: height * 2,
                                               inputWidth: width, inputHeight: height, pixels: pixels)
        let (scale, _) = mixedFXScaleControls(scaleMatches: oracle.textureFootprintScale == SIMD2<Float>(repeating: 2),
                                               footprintControl: control, pathControl: path)
        guard scale.usable else { throw RenderError.badCommand("Moving reference footprint control failed") }
        let selected = Array(pixels.indices)
        var reference = try oracle.mean(scene: scene, grid: 4, pattern: pattern)
        var differences = [MixedFXImageError]()
        for grid in [8, 16, 32] {
            let next = try oracle.mean(scene: scene, grid: grid, pattern: pattern)
            differences.append(oracle.difference(reference, next, selected: selected))
            reference = next
        }
        var current = MixedFXImageError(), reset = MixedFXImageError()
        var raw = MixedFXImageError(), candidate = MixedFXImageError()
        var byPhase = Array(repeating: (current: MixedFXImageError(), candidate: MixedFXImageError()), count: phases.count)
        for (i, pixel) in pixels.enumerated() {
            let target = reference[i]
            let spatial = mixedFXBilinear(frame.color, width: width, height: height, outputPixel: pixel, shift: shift) - target
            let correctedError = mixedFXRGB(corrected[pixel]) - target
            current.add(spatial)
            reset.add(mixedFXRGB(frame.resetControl[pixel]) - target)
            raw.add(mixedFXRGB(frame.reconstructed[pixel]) - target)
            candidate.add(correctedError)
            if reverse {
                byPhase[i % phases.count].current.add(spatial)
                byPhase[i % phases.count].candidate.add(correctedError)
            }
        }
        let fine = differences[2]
        let tolerance = max(0.001, current.rms * 0.1)
        print("Tick", tick, "reveals", pixels.count, mixedFXMaskFingerprint(pixels),
              "4→8→16→32 RMS", differences.map(\.rms), "limit", tolerance)
        if stratified {
            let reflected = try oracle.mean(scene: scene, grid: 32, pattern: .reflected)
            let agreement = oracle.difference(reference, reflected, selected: selected)
            print("Reflected 32×32 RMS", agreement.rms, "peak", agreement.peak)
            guard agreement.rms <= tolerance else {
                print("Reference layouts disagree. Quality withheld.")
                continue
            }
        }
        guard differences[0].rms > differences[1].rms, differences[1].rms > fine.rms, fine.rms <= tolerance else {
            print("Unconverged reference. Quality withheld.")
            continue
        }
        if reverse {
            for (index, error) in byPhase.enumerated() {
                print("Phase", index, "current/corrected RMS", error.current.rms, error.candidate.rms,
                      "peak", error.current.peak, error.candidate.peak)
            }
        }
        assessed += 1
        let ok = candidate.rms <= current.rms && candidate.rms <= reset.rms + fine.rms
            && candidate.peak <= reset.peak + fine.peak
        if ok { passed += 1 }
        let errors = [current, reset, raw, candidate]
        print("Current/reset/raw/corrected RMS", errors.map(\.rms), "peak", errors.map(\.peak),
              "reference peak", fine.peak, ok ? "pass" : "reject")
    }
    print("Moving ticks passed", passed, "rejected", assessed - passed, "withheld", 4 - assessed)
    guard passed == 4 else { throw RenderError.badCommand("Moving reveal quality passed \(passed)/4 ticks") }
    print("Moving reveal quality passed 4/4 ticks.")
}
