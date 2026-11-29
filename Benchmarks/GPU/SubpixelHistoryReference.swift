import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum SubpixelReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): "Subpixel history reference failed: \(message)" } }
}

private func historyComponent(_ data: Data, _ pixel: Int, _ channel: Int) -> Float {
    let i = pixel * 16 + channel * 4
    let bits = UInt32(data[i]) | UInt32(data[i+1]) << 8 | UInt32(data[i+2]) << 16 | UInt32(data[i+3]) << 24
    return Float(bitPattern: bits)
}
private func historyID(_ metadata: HistoryMetadata, _ pixel: Int) -> UInt16 {
    let i = pixel * 2
    return UInt16(metadata.identity[i]) | UInt16(metadata.identity[i+1]) << 8
}
private func historyDepth(_ metadata: HistoryMetadata, _ pixel: Int) -> Float {
    let i = pixel * 4
    let bits = UInt32(metadata.depth[i]) | UInt32(metadata.depth[i+1]) << 8
        | UInt32(metadata.depth[i+2]) << 16 | UInt32(metadata.depth[i+3]) << 24
    return Float(bitPattern: bits)
}
private func doubleMatrix(_ matrix: simd_float4x4) -> simd_double4x4 {
    func col(_ v: SIMD4<Float>) -> SIMD4<Double> { SIMD4(Double(v.x), Double(v.y), Double(v.z), Double(v.w)) }
    return simd_double4x4(columns: (col(matrix.columns.0), col(matrix.columns.1), col(matrix.columns.2), col(matrix.columns.3)))
}
private func eye(_ matrix: simd_double4x4) -> SIMD3<Double>? {
    let h = simd_inverse(matrix) * SIMD4<Double>(0, 0, 1, 0)
    guard h.w.isFinite, abs(h.w) > 1e-12 else { return nil }
    let result = SIMD3(h.x, h.y, h.z) / h.w
    return result.x.isFinite && result.y.isFinite && result.z.isFinite ? result : nil
}
private struct IndependentSubpixelCounts {
    var accepted = 0, wrongNeighborhood = 0, viewportExits = 0, grazingRejected = 0
    var positiveGrazingControls = 0, depthRejected = 0, cancellingDepthRejected = 0
    var depthRangeBuckets = [Int](repeating: 0, count: 7)
    var cornerErrorBuckets = [Int](repeating: 0, count: 7)
}

// Reconstruct world positions in double precision from the current depth, then
// independently verify accepted samples against the previous raw attachments.
// This fixture's immutable static boxes are axis-aligned; it does not claim to
// validate arbitrary meshes or unobserved subpixel occluders.
private func independentlyCheckSubpixel(_ motion: Data, frame: StreetMotionFrame, current: HistoryMetadata,
                                        previous: HistoryMetadata) throws -> IndependentSubpixelCounts {
    guard let prior = frame.previousViewProjection else { throw SubpixelReferenceError.failed("missing previous matrix") }
    let currentMatrix = doubleMatrix(frame.currentViewProjection), previousMatrix = doubleMatrix(prior)
    let inverse = simd_inverse(currentMatrix)
    guard let currentEye = eye(currentMatrix), let previousEye = eye(previousMatrix) else {
        throw SubpixelReferenceError.failed("camera reconstruction")
    }
    let normals: [SIMD3<Double>] = [[0,0,-1], [0,0,1], [-1,0,0], [1,0,0], [0,1,0], [0,-1,0]]
    var counts = IndependentSubpixelCounts()
    for y in 0..<256 { for x in 0..<256 {
        let i = y * 256 + x, id = historyID(current, i)
        let b = historyComponent(motion, i, 2), a = historyComponent(motion, i, 3)
        guard (b == 0 || b == 1), (a == 0 || a == 1), a <= b else { throw SubpixelReferenceError.failed("invalid mask") }
        if id == 0 {
            guard a == 0 && b == 0 else { throw SubpixelReferenceError.failed("unsupported pixel accepted") }
            continue
        }
        let z = Double(historyDepth(current, i))
        guard z.isFinite, (0...1).contains(z) else { throw SubpixelReferenceError.failed("current depth invalid") }
        let ndc = SIMD4<Double>((Double(x) + 0.5) / 256 * 2 - 1, 1 - (Double(y) + 0.5) / 256 * 2, z, 1)
        let h = inverse * ndc
        guard h.w.isFinite, abs(h.w) > 1e-12 else { continue }
        let world = SIMD3(h.x, h.y, h.z) / h.w
        let clip = previousMatrix * SIMD4(world, 1)
        guard clip.w.isFinite, clip.w > 0 else {
            guard a == 0 else { throw SubpixelReferenceError.failed("behind-camera history accepted") }
            continue
        }
        let px = (clip.x / clip.w * 0.5 + 0.5) * 256
        let py = (0.5 - clip.y / clip.w * 0.5) * 256
        let oldZ = clip.z / clip.w
        guard px.isFinite, py.isFinite, oldZ.isFinite else {
            guard a == 0 else { throw SubpixelReferenceError.failed("invalid projection accepted") }; continue
        }
        if px < 0 || px >= 256 || py < 0 || py >= 256 || oldZ < 0 || oldZ > 1 {
            if px < -0.05 || px >= 256.05 || py < -0.05 || py >= 256.05 || oldZ < -0.00001 || oldZ > 1.00001 {
                guard a == 0 && b == 0 else { throw SubpixelReferenceError.failed("viewport exit accepted") }
                counts.viewportExits += 1
            }
            continue
        }
        guard b == 1 else { continue }
        let vx = Double(historyComponent(motion, i, 0)), vy = Double(historyComponent(motion, i, 1))
        guard vx.isFinite, vy.isFinite, abs(px - (Double(x) + 0.5 + vx)) < 0.05,
              abs(py - (Double(y) + 0.5 + vy)) < 0.05 else {
            throw SubpixelReferenceError.failed("motion mismatch at \(x),\(y)")
        }
        let sx = Int(floor(px - 0.5)), sy = Int(floor(py - 0.5))
        let fx = px - 0.5 - Double(sx), fy = py - 0.5 - Double(sy)
        // CPU reconstruction and GPU interpolation may select adjacent bases in
        // a narrow rounding band; do not use that band as an independent verdict.
        let stableBase = min(fx, 1 - fx, fy, 1 - fy) > 0.04
        guard sx >= 1, sy >= 1, sx + 2 < 256, sy + 2 < 256 else {
            if px < 0.4 || py < 0.4 || px >= 255.6 || py >= 255.6 {
                guard a == 0 else { throw SubpixelReferenceError.failed("out-of-bounds footprint accepted") }
            }
            continue
        }
        var matches = true
        for dy in -1...2 { for dx in -1...2 {
            if historyID(previous, (sy + dy) * 256 + sx + dx) != id { matches = false }
        }}
        if stableBase && !matches {
            counts.wrongNeighborhood += 1
            guard a == 0 else { throw SubpixelReferenceError.failed("identity boundary accepted") }
        }
        let ids = [sy * 256 + sx, sy * 256 + sx + 1, (sy + 1) * 256 + sx, (sy + 1) * 256 + sx + 1]
        let depths = ids.map { Double(historyDepth(previous, $0)) }
        let validDepths = depths.allSatisfy { $0.isFinite && (0...1).contains($0) }
        let reconstructed = validDepths ? (depths[0] * (1-fx) + depths[1] * fx) * (1-fy)
            + (depths[2] * (1-fx) + depths[3] * fx) * fy : .nan
        let n = normals[(Int(id) - 1) % 6]
        let toCurrent = currentEye - world, toPrevious = previousEye - world
        let cosine = min(simd_dot(n, simd_normalize(toCurrent)), simd_dot(n, simd_normalize(toPrevious)))
        let gradient = validDepths ? (depths.max()! - depths.min()!) : .infinity
        let planarity = validDepths ? abs((depths[0] + depths[3]) - (depths[1] + depths[2])) : .infinity
        if stableBase && matches && validDepths && cosine >= 0.16 && abs(oldZ - reconstructed) <= 0.000008 {
            let limits: [Double] = [0.00004, 0.00008, 0.00016, 0.00025, 0.0005, 0.001]
            let cornerError = depths.map { abs($0 - oldZ) }.max()!
            let rangeIndex = limits.firstIndex(where: { gradient <= $0 }) ?? limits.count
            let cornerIndex = limits.firstIndex(where: { cornerError <= $0 }) ?? limits.count
            counts.depthRangeBuckets[rangeIndex] += 1
            counts.cornerErrorBuckets[cornerIndex] += 1
        }
        if stableBase && matches && validDepths && cosine < 0.14 && abs(oldZ - reconstructed) <= 0.000012
            && gradient <= 0.000159 && planarity <= 0.0000018
            && depths.allSatisfy({ abs($0 - oldZ) <= 0.000138 }) {
            counts.positiveGrazingControls += 1
            guard a == 0 else { throw SubpixelReferenceError.failed("grazing surface accepted") }
        }
        if stableBase && matches && validDepths && cosine > 0.16 && gradient > 0.00017
            && planarity <= 0.0000018 && abs(oldZ - reconstructed) < 0.000008 {
            counts.cancellingDepthRejected += 1
            guard a == 0 else { throw SubpixelReferenceError.failed("cancelling depth discontinuity accepted") }
        }
        if stableBase && matches && validDepths && abs(oldZ - reconstructed) > 0.00002 {
            counts.depthRejected += 1
            guard a == 0 else { throw SubpixelReferenceError.failed("depth mismatch accepted") }
        }
        if cosine < 0.14 && a == 0 { counts.grazingRejected += 1 }
        if a == 1 && stableBase {
            guard matches && validDepths && abs(oldZ - reconstructed) <= 0.000013 && gradient <= 0.000162
                    && depths.allSatisfy({ abs($0 - oldZ) <= 0.000142 })
                    && planarity <= 0.0000025 && cosine >= 0.14 else {
                throw SubpixelReferenceError.failed("independent acceptance mismatch at \(x),\(y)")
            }
            counts.accepted += 1
        }
    }}
    return counts
}

func runSubpixelHistoryReference(evidenceDirectory: URL? = nil) throws {
    let evidenceNames = ["strict-move.rgba32f", "subpixel-move.rgba32f", "move-prev-id.r16u", "move-prev-depth.f32",
                         "move-current-id.r16u", "move-current-depth.f32", "reveal.rgba32f", "reveal-prev-id.r16u",
                         "reveal-current-id.r16u", "corrupt-id.r16u", "edge-control.rgba32f", "edge-prev-depth.f32",
                         "edge-current-id.r16u", "edge-current-depth.f32", "cancel-motion.rgba32f", "cancel-prev-id.r16u",
                         "cancel-prev-depth.f32", "cancel-current-id.r16u", "cancel-current-depth.f32", "wrong-depth.rgba32f",
                         "wrong-depth-prev-depth.f32", "wrong-depth-prev-id.r16u", "wrong-depth-current-id.r16u",
                         "cut.rgba32f", "resize.rgba32f", "manifest.json"]
    if let dir = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard dir.path.utf8.count <= 4096, FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory),
              isDirectory.boolValue, evidenceNames.allSatisfy({ !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
        else { throw SubpixelReferenceError.failed("evidence directory must exist and output names must be unused") }
    }
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                              playerStart: [0, 0], carStart: [2, 0], goal: [0, -30])
    let strict = try MotionHarness(layout: layout, diagnostic: true, validateStaticHistory: true)
    let candidate = try MotionHarness(layout: layout, diagnostic: true, validateStaticHistory: true,
                                      historySampling: .conservativeSubpixel)
    guard let probe = candidate.probe, probe.historySampling == .conservativeSubpixel,
          strict.probe?.historySampling == .strictNearest else { throw SubpixelReferenceError.failed("sampling configuration") }
    let invalid = try StreetRenderer(color: .bgra8Unorm_srgb, layout: layout, enableMotionDiagnostics: true)
    do {
        _ = try invalid.makeMotionDiagnostic(width: 256, height: 256, historySampling: .conservativeSubpixel)
        throw SubpixelReferenceError.failed("subpixel allowed without history attachments")
    } catch StreetMotionDiagnosticError.invalidConfiguration { }
    _ = try invalid.makeMotionDiagnostic(width: 256, height: 256)
    var scene = StreetSimulation(layout: layout).snapshot
    let initialStrict = try strict.draw(scene), initialCandidate = try candidate.draw(scene)
    guard let firstA = initialStrict.motion, let firstB = initialCandidate.motion,
          firstA.allSatisfy({ $0 == 0 }), firstB.allSatisfy({ $0 == 0 }) else {
        throw SubpixelReferenceError.failed("initial frame not empty")
    }
    var previous = try readHistoryMetadata(candidate)
    var firstMovedStrict: Data?, firstMovedCandidate: Data?, firstPrevious: HistoryMetadata?, firstCurrent: HistoryMetadata?
    var firstFrame: StreetMotionFrame?
    var retained = 0, lost = 0, gained = 0, independentlyAccepted = 0, boundaryRejected = 0, grazing = 0, exits = 0
    var ranges = [Int](repeating: 0, count: 7), corners = [Int](repeating: 0, count: 7)
    for _ in 0..<3 {
        scene.player.position.x += 0.17
        scene.player.position.y -= 0.08
        let a = try strict.draw(scene), b = try candidate.draw(scene)
        guard a.color == b.color, let am = a.motion, let bm = b.motion, let frame = b.frame, frame.status == .paired else {
            throw SubpixelReferenceError.failed("matched render or pair")
        }
        let current = try readHistoryMetadata(candidate), strictCurrent = try readHistoryMetadata(strict)
        guard current.identity == strictCurrent.identity, current.depth == strictCurrent.depth else {
            throw SubpixelReferenceError.failed("history attachments differ between policies")
        }
        let checked = try independentlyCheckSubpixel(bm, frame: frame, current: current, previous: previous)
        independentlyAccepted += checked.accepted; boundaryRejected += checked.wrongNeighborhood
        grazing += checked.positiveGrazingControls; exits += checked.viewportExits
        for i in 0..<7 { ranges[i] += checked.depthRangeBuckets[i]; corners[i] += checked.cornerErrorBuckets[i] }
        for i in 0..<(256 * 256) {
            let sb = historyComponent(am, i, 2), cb = historyComponent(bm, i, 2)
            guard sb == cb else { throw SubpixelReferenceError.failed("projection availability changed") }
            if sb == 1 {
                guard abs(historyComponent(am, i, 0) - historyComponent(bm, i, 0)) < 0.001,
                      abs(historyComponent(am, i, 1) - historyComponent(bm, i, 1)) < 0.001 else {
                    throw SubpixelReferenceError.failed("motion changed")
                }
            }
            let sa = historyComponent(am, i, 3) == 1, ca = historyComponent(bm, i, 3) == 1
            if sa && ca { retained += 1 } else if sa { lost += 1 } else if ca { gained += 1 }
        }
        if firstMovedCandidate == nil {
            firstMovedStrict = am; firstMovedCandidate = bm; firstPrevious = previous; firstCurrent = current; firstFrame = frame
        }
        previous = current
    }
    print("Independent non-grazing depth-range and corner-error bins (≤0.00004, .00008, .00016, .00025, .0005, .001, larger): \(ranges); \(corners).")
    guard gained > 2000, independentlyAccepted > 2000, boundaryRejected > 100, grazing > 20, exits > 0 else {
        throw SubpixelReferenceError.failed("coverage gained \(gained), accepted \(independentlyAccepted), boundary \(boundaryRejected), grazing \(grazing), exits \(exits)")
    }
    print("Three fractional moves: strict retained \(retained), strict-only \(lost), subpixel-only \(gained); independently accepted \(independentlyAccepted), identity-boundary rejects \(boundaryRejected), isolated grazing rejects \(grazing), viewport exits \(exits).")

    // Test an unsupported moving occluder in both directions with no camera change.
    scene.player.position.x = 0; probe.cameraCut()
    let car = try candidate.draw(scene)
    guard let initialCut = car.motion, initialCut.allSatisfy({ $0 == 0 }) else { throw SubpixelReferenceError.failed("cut before occluder") }
    let carMetadata = try readHistoryMetadata(candidate)
    var absent = scene; absent.car.position = [0, 100]
    let revealed = try candidate.draw(absent)
    guard let revealMotion = revealed.motion else { throw SubpixelReferenceError.failed("reveal frame") }
    let revealedMetadata = try readHistoryMetadata(candidate)
    var reveals = 0
    for i in 0..<(256 * 256) where historyID(carMetadata, i) == 0 && historyID(revealedMetadata, i) != 0
        && historyComponent(revealMotion, i, 2) == 1 {
        guard historyComponent(revealMotion, i, 3) == 0 else { throw SubpixelReferenceError.failed("newly uncovered pixel accepted") }
        reveals += 1
    }
    let hidden = try candidate.draw(scene)
    guard let hiddenMotion = hidden.motion else { throw SubpixelReferenceError.failed("hidden frame") }
    let hiddenMetadata = try readHistoryMetadata(candidate)
    var hides = 0
    for i in 0..<(256 * 256) where historyID(revealedMetadata, i) != 0 && historyID(hiddenMetadata, i) == 0 {
        guard historyComponent(hiddenMotion, i, 2) == 0 && historyComponent(hiddenMotion, i, 3) == 0 else {
            throw SubpixelReferenceError.failed("moving occluder accepted")
        }
        hides += 1
    }
    guard reveals > 20, hides > 20 else { throw SubpixelReferenceError.failed("occluder coverage \(reveals)/\(hides)") }
    print("Moving occluder: \(reveals) revealed and \(hides) newly hidden pixels rejected.")

    // Isolated previous-identity corruption on a sparse 8-pixel grid exercises
    // identity boundaries without rejecting the entire image.
    probe.cameraCut(); _ = try candidate.draw(absent)
    let readyMetadata = try readHistoryMetadata(candidate)
    guard let oldIdentity = probe.completedIdentityTexture else { throw SubpixelReferenceError.failed("missing identity") }
    var damaged = readyMetadata.identity
    for y in stride(from: 0, to: 256, by: 8) { for x in stride(from: 0, to: 256, by: 8) {
        let i = y * 256 + x
        if historyID(readyMetadata, i) != 0 { damaged[i * 2 + 1] ^= 0x80 }
    }}
    let buffer = damaged.withUnsafeBytes { raw -> (any MTLBuffer)? in
        guard let base = raw.baseAddress else { return nil }
        return candidate.renderer.device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
    }
    guard let buffer, let command = candidate.renderer.queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else {
        throw SubpixelReferenceError.failed("identity corruption resources")
    }
    blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: 256 * 2, sourceBytesPerImage: 256 * 256 * 2,
              sourceSize: MTLSize(width: 256, height: 256, depth: 1), to: oldIdentity,
              destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.endEncoding(); command.commit(); command.waitUntilCompleted()
    guard command.status == .completed else { throw SubpixelReferenceError.failed("identity corruption completion") }
    let damagedPrevious = HistoryMetadata(identity: damaged, depth: readyMetadata.depth)
    absent.player.position.x += 0.17
    absent.player.position.y -= 0.08
    let edgeControl = try candidate.draw(absent)
    guard let edgeMotion = edgeControl.motion, let edgeFrame = edgeControl.frame else { throw SubpixelReferenceError.failed("edge control") }
    let edgeCurrent = try readHistoryMetadata(candidate)
    let edgeCheck = try independentlyCheckSubpixel(edgeMotion, frame: edgeFrame, current: edgeCurrent, previous: damagedPrevious)
    guard edgeCheck.wrongNeighborhood > 100, edgeCheck.accepted > 100 else {
        throw SubpixelReferenceError.failed("localized identity coverage \(edgeCheck.wrongNeighborhood)/\(edgeCheck.accepted)")
    }
    print("Sparse corrupted identity: \(edgeCheck.wrongNeighborhood) boundary samples rejected while \(edgeCheck.accepted) remained eligible.")

    // Make a same-identity depth discontinuity whose two sides can average to
    // the expected value. A depth-only interpolation would accept those samples;
    // the bounded range/corner checks must reject them.
    probe.cameraCut(); _ = try candidate.draw(absent)
    guard let depthToCorrupt = probe.completedDepthTexture else { throw SubpixelReferenceError.failed("missing cancellation depth") }
    let copyDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 256, height: 256, mipmapped: false)
    copyDescriptor.storageMode = .private; copyDescriptor.usage = [.renderTarget, .shaderRead]
    guard let savedDepth = candidate.renderer.device.makeTexture(descriptor: copyDescriptor),
          let perturbCommand = candidate.renderer.queue.makeCommandBuffer(), let copy = perturbCommand.makeBlitCommandEncoder() else {
        throw SubpixelReferenceError.failed("cancellation resources")
    }
    copy.copy(from: depthToCorrupt, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(x: 0, y: 0, z: 0),
              sourceSize: .init(width: 256, height: 256, depth: 1), to: savedDepth,
              destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init(x: 0, y: 0, z: 0))
    copy.endEncoding()
    let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 depth_test_vertex(uint i [[vertex_id]]) {
            constexpr float2 triangle[] = {float2(-1,-1), float2(3,-1), float2(-1,3)};
            return float4(triangle[i], 0, 1);
        }
        struct DepthOut { float value [[depth(any)]]; };
        fragment DepthOut depth_test_fragment(float4 p [[position]], depth2d<float> source [[texture(0)]]) {
            constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
            float2 size = float2(source.get_width(), source.get_height());
            float depth = source.sample(nearest, (floor(p.xy) + 0.5f) / size);
            float offset = (int(p.x) & 1) == 0 ? 0.0002f : -0.0002f;
            return { clamp(depth + offset, 0.0f, 1.0f) };
        }
        """
    let library = try candidate.renderer.device.makeLibrary(source: source, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "depth_test_vertex")
    descriptor.fragmentFunction = library.makeFunction(name: "depth_test_fragment")
    descriptor.depthAttachmentPixelFormat = .depth32Float
    let pipeline = try candidate.renderer.device.makeRenderPipelineState(descriptor: descriptor)
    let stateDescriptor = MTLDepthStencilDescriptor()
    stateDescriptor.depthCompareFunction = .always; stateDescriptor.isDepthWriteEnabled = true
    guard let depthState = candidate.renderer.device.makeDepthStencilState(descriptor: stateDescriptor) else {
        throw SubpixelReferenceError.failed("cancellation depth state")
    }
    let perturbPass = MTLRenderPassDescriptor()
    perturbPass.depthAttachment.texture = depthToCorrupt; perturbPass.depthAttachment.loadAction = .dontCare
    perturbPass.depthAttachment.storeAction = .store
    guard let perturb = perturbCommand.makeRenderCommandEncoder(descriptor: perturbPass) else {
        throw SubpixelReferenceError.failed("cancellation encoder")
    }
    perturb.setRenderPipelineState(pipeline); perturb.setDepthStencilState(depthState)
    perturb.setFragmentTexture(savedDepth, index: 0)
    perturb.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); perturb.endEncoding()
    perturbCommand.commit(); perturbCommand.waitUntilCompleted()
    guard perturbCommand.status == .completed else { throw SubpixelReferenceError.failed("cancellation completion") }
    let distortedPrevious = try readHistoryMetadata(candidate)
    var shifted = absent; shifted.player.position.x += 0.17; shifted.player.position.y -= 0.08
    let distorted = try candidate.draw(shifted)
    guard let distortedMotion = distorted.motion, let distortedFrame = distorted.frame else { throw SubpixelReferenceError.failed("cancellation frame") }
    let distortedCurrent = try readHistoryMetadata(candidate)
    let cancellationCheck = try independentlyCheckSubpixel(distortedMotion, frame: distortedFrame,
                                                           current: distortedCurrent, previous: distortedPrevious)
    guard cancellationCheck.cancellingDepthRejected > 20 else {
        throw SubpixelReferenceError.failed("cancelling depth coverage \(cancellationCheck.cancellingDepthRejected)")
    }
    print("Corrupted depth with cancelling interpolation: \(cancellationCheck.cancellingDepthRejected) otherwise-matching samples rejected.")
    absent = shifted
    _ = try candidate.draw(absent)
    guard let oldDepth = probe.completedDepthTexture else { throw SubpixelReferenceError.failed("missing previous depth") }
    let depthPass = MTLRenderPassDescriptor()
    depthPass.depthAttachment.texture = oldDepth; depthPass.depthAttachment.loadAction = .clear
    depthPass.depthAttachment.storeAction = .store; depthPass.depthAttachment.clearDepth = 0
    guard let depthCommand = candidate.renderer.queue.makeCommandBuffer(), let depthEncoder = depthCommand.makeRenderCommandEncoder(descriptor: depthPass)
    else { throw SubpixelReferenceError.failed("depth corruption resources") }
    depthEncoder.endEncoding(); depthCommand.commit(); depthCommand.waitUntilCompleted()
    guard depthCommand.status == .completed else { throw SubpixelReferenceError.failed("depth corruption completion") }
    let wrongDepthPrevious = try readHistoryMetadata(candidate)
    let wrongDepth = try candidate.draw(absent)
    let wrongDepthCurrent = try readHistoryMetadata(candidate)
    guard let wrongDepthMotion = wrongDepth.motion else { throw SubpixelReferenceError.failed("depth control") }
    var wrongDepthCount = 0
    for i in 0..<(256 * 256) where historyComponent(wrongDepthMotion, i, 2) == 1 {
        guard historyComponent(wrongDepthMotion, i, 3) == 0 else { throw SubpixelReferenceError.failed("wrong depth accepted") }
        wrongDepthCount += 1
    }
    guard wrongDepthCount > 1000 else { throw SubpixelReferenceError.failed("depth rejection coverage") }
    print("Corrupted prior depth: \(wrongDepthCount) projected samples rejected.")

    probe.cameraCut(); let cut = try candidate.draw(absent)
    guard let cutMotion = cut.motion, cutMotion.allSatisfy({ $0 == 0 }) else { throw SubpixelReferenceError.failed("cut output") }
    _ = try candidate.draw(absent)
    candidate.renderer.resetCamera(); let reset = try candidate.draw(absent)
    guard let resetMotion = reset.motion, resetMotion.allSatisfy({ $0 == 0 }) else { throw SubpixelReferenceError.failed("reset output") }
    _ = try candidate.draw(absent)
    try candidate.resize(width: 128, height: 128)
    let resize = try candidate.draw(absent)
    guard let resizeMotion = resize.motion, resizeMotion.allSatisfy({ $0 == 0 }) else { throw SubpixelReferenceError.failed("resize output") }

    let strictPerf = try MotionHarness(layout: layout, diagnostic: true, width: 1280, height: 720, validateStaticHistory: true)
    let candidatePerf = try MotionHarness(layout: layout, diagnostic: true, width: 1280, height: 720,
                                          validateStaticHistory: true, historySampling: .conservativeSubpixel)
    let perfScene = StreetSimulation(layout: layout).snapshot
    var gpuA = [Double](), gpuB = [Double](), cpuA = [Double](), cpuB = [Double](), wallA = [Double](), wallB = [Double]()
    for i in 0..<130 {
        let pair = i.isMultiple(of: 2) ? [(strictPerf, false), (candidatePerf, true)] : [(candidatePerf, true), (strictPerf, false)]
        for (harness, enabled) in pair {
            let start = ProcessInfo.processInfo.systemUptime, command = try harness.encode(perfScene)
            let encoded = ProcessInfo.processInfo.systemUptime
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, harness.probe?.finishPending() == true else { throw SubpixelReferenceError.failed("timed completion") }
            if i >= 10 {
                let gpu = (command.gpuEndTime - command.gpuStartTime) * 1000, cpu = (encoded - start) * 1000
                let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if enabled { gpuB.append(gpu); cpuB.append(cpu); wallB.append(wall) }
                else { gpuA.append(gpu); cpuA.append(cpu); wallA.append(wall) }
            }
        }
    }
    guard let ga = FrameStatistics(milliseconds: gpuA), let gb = FrameStatistics(milliseconds: gpuB),
          let ca = FrameStatistics(milliseconds: cpuA), let cb = FrameStatistics(milliseconds: cpuB),
          let wa = FrameStatistics(milliseconds: wallA), let wb = FrameStatistics(milliseconds: wallB) else {
        throw SubpixelReferenceError.failed("timing")
    }
    print(String(format: "1280×720, 10 warmup + 120 alternating pairs, strict → subpixel: GPU p50/p95 %.4f/%.4f → %.4f/%.4f ms; CPU encode %.4f/%.4f → %.4f/%.4f ms; CPU+wait %.4f/%.4f → %.4f/%.4f ms.",
                 ga.medianMilliseconds, ga.p95Milliseconds, gb.medianMilliseconds, gb.p95Milliseconds,
                 ca.medianMilliseconds, ca.p95Milliseconds, cb.medianMilliseconds, cb.p95Milliseconds,
                 wa.medianMilliseconds, wa.p95Milliseconds, wb.medianMilliseconds, wb.p95Milliseconds))
    print("Both history modes use 28 logical bytes/pixel; subpixel adds no textures. This is not color-history certification or display pacing.")
    if let directory = evidenceDirectory {
        guard let strictMove = firstMovedStrict, let subpixelMove = firstMovedCandidate,
              let old = firstPrevious, let current = firstCurrent, let firstFrame,
              let firstPreviousMatrix = firstFrame.previousViewProjection,
              let edgePreviousMatrix = edgeFrame.previousViewProjection,
              let cancelPreviousMatrix = distortedFrame.previousViewProjection else {
            throw SubpixelReferenceError.failed("evidence source")
        }
        func columns(_ matrix: simd_float4x4) -> [[Float]] {
            (0..<4).map { c in (0..<4).map { r in matrix[c][r] } }
        }
        let outputs: [(String, Data)] = [("strict-move.rgba32f", strictMove), ("subpixel-move.rgba32f", subpixelMove),
            ("move-prev-id.r16u", old.identity), ("move-prev-depth.f32", old.depth),
            ("move-current-id.r16u", current.identity), ("move-current-depth.f32", current.depth),
            ("reveal.rgba32f", revealMotion), ("reveal-prev-id.r16u", carMetadata.identity),
            ("reveal-current-id.r16u", revealedMetadata.identity), ("corrupt-id.r16u", damaged),
            ("edge-control.rgba32f", edgeMotion), ("edge-prev-depth.f32", readyMetadata.depth),
            ("edge-current-id.r16u", edgeCurrent.identity), ("edge-current-depth.f32", edgeCurrent.depth),
            ("cancel-motion.rgba32f", distortedMotion), ("cancel-prev-id.r16u", distortedPrevious.identity),
            ("cancel-prev-depth.f32", distortedPrevious.depth), ("cancel-current-id.r16u", distortedCurrent.identity),
            ("cancel-current-depth.f32", distortedCurrent.depth), ("wrong-depth.rgba32f", wrongDepthMotion),
            ("wrong-depth-prev-depth.f32", wrongDepthPrevious.depth), ("wrong-depth-prev-id.r16u", wrongDepthPrevious.identity),
            ("wrong-depth-current-id.r16u", wrongDepthCurrent.identity), ("cut.rgba32f", cutMotion), ("resize.rgba32f", resizeMotion)]
        for (name, data) in outputs { try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting) }
        let summary: [String: Any] = ["size": [256, 256], "strictRetained": retained, "strictOnly": lost,
            "subpixelOnly": gained, "independentlyAccepted": independentlyAccepted, "identityBoundaryRejected": boundaryRejected,
            "isolatedGrazingRejected": grazing, "viewportExits": exits, "revealedRejected": reveals, "hiddenUnsupported": hides,
            "sparseIdentityRejected": edgeCheck.wrongNeighborhood, "wrongDepthRejected": wrongDepthCount,
            "cancellingDepthRejected": cancellationCheck.cancellingDepthRejected,
            "depthTolerance": 0.00001, "depthRangeLimit": 0.00016, "cornerDepthTolerance": 0.00014, "planarityLimit": 0.000002,
            "minimumViewCosine": 0.15, "identityNeighborhood": [4, 4], "logicalBytesPerPixel": 28,
            "gpuStrictP50ms": ga.medianMilliseconds, "gpuSubpixelP50ms": gb.medianMilliseconds,
            "gpuStrictP95ms": ga.p95Milliseconds, "gpuSubpixelP95ms": gb.p95Milliseconds,
            "moveCurrentWorldToClipColumns": columns(firstFrame.currentViewProjection),
            "movePreviousWorldToClipColumns": columns(firstPreviousMatrix),
            "edgeCurrentWorldToClipColumns": columns(edgeFrame.currentViewProjection),
            "edgePreviousWorldToClipColumns": columns(edgePreviousMatrix),
            "cancelCurrentWorldToClipColumns": columns(distortedFrame.currentViewProjection),
            "cancelPreviousWorldToClipColumns": columns(cancelPreviousMatrix)]
        let json = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
    }
    print("Subpixel history reference passed. Geometric sampled evidence only; no temporal color accumulation.")
}
