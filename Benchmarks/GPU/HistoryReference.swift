import AegisCore
import AegisMetal
import Foundation
import Metal
import simd

private enum HistoryReferenceError: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case .failed(let message): "History reference failed: \(message)" } }
}

private struct HistoryMetadata {
    let identity: Data
    let depth: Data
}

private func readHistoryMetadata(_ harness: MotionHarness) throws -> HistoryMetadata {
    guard let probe = harness.probe, let identity = probe.completedIdentityTexture,
          let depth = probe.completedDepthTexture, harness.width.isMultiple(of: 128),
          let idBytes = harness.renderer.device.makeBuffer(length: harness.width * harness.height * 2, options: .storageModeShared),
          let depthBytes = harness.renderer.device.makeBuffer(length: harness.width * harness.height * 4, options: .storageModeShared),
          let command = harness.renderer.queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder()
    else { throw HistoryReferenceError.failed("metadata resources") }
    let origin = MTLOrigin(x: 0, y: 0, z: 0), size = MTLSize(width: harness.width, height: harness.height, depth: 1)
    blit.copy(from: identity, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
              to: idBytes, destinationOffset: 0, destinationBytesPerRow: harness.width * 2,
              destinationBytesPerImage: harness.width * harness.height * 2)
    blit.copy(from: depth, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin, sourceSize: size,
              to: depthBytes, destinationOffset: 0, destinationBytesPerRow: harness.width * 4,
              destinationBytesPerImage: harness.width * harness.height * 4)
    blit.endEncoding(); command.commit(); command.waitUntilCompleted()
    guard command.status == .completed else { throw HistoryReferenceError.failed("metadata readback") }
    return HistoryMetadata(identity: Data(bytes: idBytes.contents(), count: harness.width * harness.height * 2),
                           depth: Data(bytes: depthBytes.contents(), count: harness.width * harness.height * 4))
}

func runHistoryReference(evidenceDirectory: URL? = nil) throws {
    let evidenceNames = ["initial.rgba32f", "stationary.rgba32f", "move.rgba32f", "move-prev-id.r16u", "move-prev-depth.f32",
                         "move-current-id.r16u", "move-current-depth.f32", "revealed.rgba32f", "hidden.rgba32f",
                         "occluder-prev-id.r16u", "occluder-prev-depth.f32", "occluder-current-id.r16u", "occluder-current-depth.f32",
                         "wrong-id.rgba32f", "corrupt-id.r16u", "wrong-id-current.r16u", "wrong-id-prev-depth.f32",
                         "wrong-depth.rgba32f", "corrupt-depth.f32", "wrong-depth-prev-id.r16u", "wrong-depth-current-id.r16u",
                         "cut.rgba32f", "reset.rgba32f", "resize.rgba32f", "occluder-present.ppm", "occluder-absent.ppm", "manifest.json"]
    if let directory = evidenceDirectory {
        var isDirectory: ObjCBool = false
        guard directory.path.utf8.count <= 4096,
              FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              evidenceNames.allSatisfy({ !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) })
        else { throw HistoryReferenceError.failed("evidence directory must exist and contain none of the output names") }
    }
    let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [],
                              playerStart: [0, 0], carStart: [2, 0], goal: [0, -30])
    let harness = try MotionHarness(layout: layout, diagnostic: true, validateStaticHistory: true)
    guard let probe = harness.probe else { throw HistoryReferenceError.failed("missing probe") }
    var scene = StreetSimulation(layout: layout).snapshot
    let first = try harness.draw(scene)
    guard first.frame?.status == .noPrevious(.initial), let firstMotion = first.motion,
          firstMotion.allSatisfy({ $0 == 0 }), probe.completedIdentityTexture != nil,
          probe.completedDepthTexture != nil else { throw HistoryReferenceError.failed("initial history") }
    let firstMetadata = try readHistoryMetadata(harness)
    guard let firstIDTexture = probe.completedIdentityTexture, let firstDepthTexture = probe.completedDepthTexture
    else { throw HistoryReferenceError.failed("first attachments") }
    let second = try harness.draw(scene)
    guard second.frame?.status == .paired, let data = second.motion else { throw HistoryReferenceError.failed("paired history") }
    let secondMetadata = try readHistoryMetadata(harness)
    guard firstMetadata.identity == secondMetadata.identity, firstMetadata.depth == secondMetadata.depth,
          let secondIDTexture = probe.completedIdentityTexture, let secondDepthTexture = probe.completedDepthTexture,
          firstIDTexture !== secondIDTexture, firstDepthTexture !== secondDepthTexture else {
        throw HistoryReferenceError.failed("stationary attachment identity or ping-pong")
    }
    func component(_ bytes: Data, _ pixel: Int, _ channel: Int) -> Float {
        let i = pixel * 16 + channel * 4
        let bits = UInt32(bytes[i]) | UInt32(bytes[i+1]) << 8 | UInt32(bytes[i+2]) << 16 | UInt32(bytes[i+3]) << 24
        return Float(bitPattern: bits)
    }
    var projected = 0, eligible = 0
    for i in 0..<(256 * 256) {
        let b = component(data, i, 2), a = component(data, i, 3)
        guard (b == 0 || b == 1), (a == 0 || a == 1), a <= b else { throw HistoryReferenceError.failed("invalid masks") }
        if b == 1 { projected += 1 }
        if a == 1 { eligible += 1 }
    }
    guard eligible > 1000 else { throw HistoryReferenceError.failed("too few stationary matches: \(eligible)/\(projected)") }
    print("Stationary static history: \(eligible)/\(projected) projected pixels satisfy depth/identity reference.")
    func id(_ metadata: HistoryMetadata, _ pixel: Int) -> UInt16 {
        let i = pixel * 2
        return UInt16(metadata.identity[i]) | UInt16(metadata.identity[i + 1]) << 8
    }
    func depth(_ metadata: HistoryMetadata, _ pixel: Int) -> Float {
        let i = pixel * 4
        let bits = UInt32(metadata.depth[i]) | UInt32(metadata.depth[i+1]) << 8
            | UInt32(metadata.depth[i+2]) << 16 | UInt32(metadata.depth[i+3]) << 24
        return Float(bitPattern: bits)
    }
    func double(_ matrix: simd_float4x4) -> simd_double4x4 {
        func col(_ v: SIMD4<Float>) -> SIMD4<Double> { SIMD4(Double(v.x), Double(v.y), Double(v.z), Double(v.w)) }
        return simd_double4x4(columns: (col(matrix.columns.0), col(matrix.columns.1), col(matrix.columns.2), col(matrix.columns.3)))
    }
    func independentlyCheck(_ motion: Data, _ frame: StreetMotionFrame, current: HistoryMetadata,
                            previous: HistoryMetadata) throws -> (accepted: Int, exits: Int, wrongID: Int) {
        guard let old = frame.previousViewProjection else { throw HistoryReferenceError.failed("missing previous matrix") }
        let inverse = simd_inverse(double(frame.currentViewProjection)), previousMatrix = double(old)
        var accepted = 0, exits = 0, wrongID = 0
        for y in 0..<256 { for x in 0..<256 {
            let i = y * 256 + x, currentID = id(current, i)
            let b = component(motion, i, 2), a = component(motion, i, 3)
            guard (b == 0 || b == 1), (a == 0 || a == 1), a <= b else { throw HistoryReferenceError.failed("invalid mask channels") }
            if currentID == 0 {
                guard a == 0, b == 0 else { throw HistoryReferenceError.failed("unsupported pixel eligible") }
                continue
            }
            let z = depth(current, i)
            guard z.isFinite, z >= 0, z <= 1 else { throw HistoryReferenceError.failed("invalid current depth") }
            let ndc = SIMD4<Double>((Double(x) + 0.5) / 256 * 2 - 1, 1 - (Double(y) + 0.5) / 256 * 2, Double(z), 1)
            let homogeneous = inverse * ndc
            guard homogeneous.w.isFinite, abs(homogeneous.w) > 1e-12 else { continue }
            let world = homogeneous / homogeneous.w, oldClip = previousMatrix * world
            guard oldClip.w.isFinite, oldClip.w > 0 else { if b == 0 { exits += 1 }; continue }
            let px = (oldClip.x / oldClip.w * 0.5 + 0.5) * 256
            let py = (0.5 - oldClip.y / oldClip.w * 0.5) * 256
            let oldZ = oldClip.z / oldClip.w
            if px < 0 || px >= 256 || py < 0 || py >= 256 || oldZ < 0 || oldZ > 1 {
                // Ignore only a narrow CPU/GPU rounding band at the clip boundary.
                if px < -0.05 || px >= 256.05 || py < -0.05 || py >= 256.05 || oldZ < -0.00001 || oldZ > 1.00001 {
                    guard b == 0, a == 0 else { throw HistoryReferenceError.failed("viewport exit accepted") }
                    exits += 1
                }
                continue
            }
            if b == 0 { continue }
            let sx = Int(px), sy = Int(py), j = sy * 256 + sx, oldID = id(previous, j)
            if oldID != currentID { wrongID += 1; guard a == 0 else { throw HistoryReferenceError.failed("wrong identity accepted") } }
            if a == 1 {
                let vx = Double(component(motion, i, 0)), vy = Double(component(motion, i, 1))
                let stored = Double(depth(previous, j))
                guard sx > 0, sy > 0, sx < 255, sy < 255, oldID == currentID, currentID != 0, stored.isFinite,
                      abs(px - (Double(x) + 0.5 + vx)) < 0.04,
                      abs(py - (Double(y) + 0.5 + vy)) < 0.04,
                      abs(px - (Double(sx) + 0.5)) <= 0.128,
                      abs(py - (Double(sy) + 0.5)) <= 0.128,
                      abs(oldZ - stored) <= 0.000012 else {
                    throw HistoryReferenceError.failed("independent depth/identity validation at \(x),\(y)")
                }
                for dy in -1...1 { for dx in -1...1 {
                    guard id(previous, (sy + dy) * 256 + sx + dx) == currentID else {
                        throw HistoryReferenceError.failed("accepted sampled identity edge")
                    }
                }}
                accepted += 1
            }
        }}
        return (accepted, exits, wrongID)
    }
    guard let stationaryFrame = second.frame else { throw HistoryReferenceError.failed("stationary frame") }
    let stationaryCheck = try independentlyCheck(data, stationaryFrame, current: secondMetadata, previous: firstMetadata)
    guard stationaryCheck.accepted == eligible else { throw HistoryReferenceError.failed("stationary independent count") }
    scene.player.position.x += 0.5
    let moved = try harness.draw(scene)
    guard let movedMotion = moved.motion, let movedFrame = moved.frame, movedFrame.status == .paired else {
        throw HistoryReferenceError.failed("moved frame")
    }
    let movedMetadata = try readHistoryMetadata(harness)
    let movedCheck = try independentlyCheck(movedMotion, movedFrame, current: movedMetadata, previous: secondMetadata)
    guard movedCheck.accepted > 100, movedCheck.exits > 0, movedCheck.wrongID > 0 else {
        throw HistoryReferenceError.failed("camera movement coverage: \(movedCheck)")
    }
    print("Moving camera: \(movedCheck.accepted) independently checked eligible pixels, \(movedCheck.exits) viewport exits, \(movedCheck.wrongID) rejected identity mismatches.")

    scene.player.position.x = 0
    probe.cameraCut()
    guard probe.completedFrame == nil, probe.completedIdentityTexture == nil, probe.completedDepthTexture == nil else {
        throw HistoryReferenceError.failed("cut exposed stale attachments")
    }
    let withCar = try harness.draw(scene)
    guard withCar.frame?.status == .noPrevious(.cameraCut), let cutBeforeOccluder = withCar.motion,
          cutBeforeOccluder.allSatisfy({ $0 == 0 }) else { throw HistoryReferenceError.failed("camera cut") }
    let carMetadata = try readHistoryMetadata(harness)
    guard carMetadata.identity == firstMetadata.identity else { throw HistoryReferenceError.failed("static identity changed after cut") }
    var absent = scene; absent.car.position = [0, 100]
    let revealed = try harness.draw(absent)
    guard let revealedMotion = revealed.motion else { throw HistoryReferenceError.failed("revealed frame") }
    let revealedMetadata = try readHistoryMetadata(harness)
    var revealedPixels = 0, invalidReveal = 0
    for i in 0..<(256 * 256) where withCar.color[i*4..<i*4+4] != revealed.color[i*4..<i*4+4] {
        if id(carMetadata, i) == 0 && id(revealedMetadata, i) != 0 && component(revealedMotion, i, 2) == 1 {
            revealedPixels += 1
            if component(revealedMotion, i, 3) == 0 { invalidReveal += 1 }
        }
    }
    guard revealedPixels > 20, invalidReveal == revealedPixels else { throw HistoryReferenceError.failed("disocclusion: \(invalidReveal)/\(revealedPixels)") }
    let hidden = try harness.draw(scene)
    guard let hiddenMotion = hidden.motion else { throw HistoryReferenceError.failed("occluder frame") }
    let hiddenMetadata = try readHistoryMetadata(harness)
    var hiddenPixels = 0
    for i in 0..<(256 * 256) where revealed.color[i*4..<i*4+4] != hidden.color[i*4..<i*4+4] {
        if id(revealedMetadata, i) != 0 && id(hiddenMetadata, i) == 0 {
            guard component(hiddenMotion, i, 2) == 0, component(hiddenMotion, i, 3) == 0 else {
                throw HistoryReferenceError.failed("moving occluder marked eligible")
            }
            hiddenPixels += 1
        }
    }
    guard hiddenPixels > 20 else { throw HistoryReferenceError.failed("occluder control lacks pixels") }
    print("Moving occluder: \(revealedPixels) newly revealed static pixels rejected; \(hiddenPixels) newly hidden pixels unsupported.")

    // Deliberately corrupt test-owned previous attachments to isolate the identity
    // and depth conditions. Real consumers must treat these textures as read-only.
    _ = try harness.draw(absent)
    let ready = try harness.draw(absent)
    guard let readyMotion = ready.motion,
          (0..<(256 * 256)).filter({ component(readyMotion, $0, 3) == 1 }).count > 1000,
          let oldIdentity = probe.completedIdentityTexture else { throw HistoryReferenceError.failed("identity control baseline") }
    let readyMetadata = try readHistoryMetadata(harness)
    var changedIdentity = readyMetadata.identity
    for i in 0..<(256 * 256) where id(readyMetadata, i) != 0 { changedIdentity[i * 2 + 1] ^= 0x80 }
    let idBuffer = changedIdentity.withUnsafeBytes { raw -> (any MTLBuffer)? in
        guard let base = raw.baseAddress else { return nil }
        return harness.renderer.device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
    }
    guard let idBuffer, let idCommand = harness.renderer.queue.makeCommandBuffer(), let idBlit = idCommand.makeBlitCommandEncoder()
    else { throw HistoryReferenceError.failed("identity control resources") }
    idBlit.copy(from: idBuffer, sourceOffset: 0, sourceBytesPerRow: 256 * 2, sourceBytesPerImage: 256 * 256 * 2,
                sourceSize: MTLSize(width: 256, height: 256, depth: 1), to: oldIdentity,
                destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    idBlit.endEncoding(); idCommand.commit(); idCommand.waitUntilCompleted()
    guard idCommand.status == .completed else { throw HistoryReferenceError.failed("identity corruption command") }
    let wrongIdentity = try harness.draw(absent)
    guard let wrongIdentityMotion = wrongIdentity.motion, wrongIdentity.frame?.status == .paired else {
        throw HistoryReferenceError.failed("wrong identity frame")
    }
    let wrongIdentityMetadata = try readHistoryMetadata(harness)
    var identityRejected = 0
    for i in 0..<(256 * 256) where component(wrongIdentityMotion, i, 2) == 1 {
        guard component(wrongIdentityMotion, i, 3) == 0 else { throw HistoryReferenceError.failed("corrupted identity accepted") }
        identityRejected += 1
    }
    guard identityRejected > 1000 else { throw HistoryReferenceError.failed("identity corruption coverage") }
    let restored = try harness.draw(absent)
    guard let restoredMotion = restored.motion,
          (0..<(256 * 256)).filter({ component(restoredMotion, $0, 3) == 1 }).count > 1000,
          let oldDepth = probe.completedDepthTexture else { throw HistoryReferenceError.failed("history recovery") }
    let depthPass = MTLRenderPassDescriptor()
    depthPass.depthAttachment.texture = oldDepth
    depthPass.depthAttachment.loadAction = .clear; depthPass.depthAttachment.storeAction = .store
    depthPass.depthAttachment.clearDepth = 0
    guard let depthCommand = harness.renderer.queue.makeCommandBuffer(),
          let depthEncoder = depthCommand.makeRenderCommandEncoder(descriptor: depthPass)
    else { throw HistoryReferenceError.failed("depth control resources") }
    depthEncoder.endEncoding(); depthCommand.commit(); depthCommand.waitUntilCompleted()
    guard depthCommand.status == .completed else { throw HistoryReferenceError.failed("depth corruption command") }
    let corruptDepthMetadata = try readHistoryMetadata(harness)
    let wrongDepth = try harness.draw(absent)
    guard let wrongDepthMotion = wrongDepth.motion, wrongDepth.frame?.status == .paired else {
        throw HistoryReferenceError.failed("wrong depth frame")
    }
    let wrongDepthMetadata = try readHistoryMetadata(harness)
    var depthRejected = 0
    for i in 0..<(256 * 256) where component(wrongDepthMotion, i, 2) == 1 {
        guard component(wrongDepthMotion, i, 3) == 0 else { throw HistoryReferenceError.failed("corrupted depth accepted") }
        depthRejected += 1
    }
    guard depthRejected > 1000 else { throw HistoryReferenceError.failed("depth corruption coverage") }
    print("Isolated controls: \(identityRejected) wrong-identity and \(depthRejected) wrong-depth projections rejected.")

    _ = try harness.draw(absent)
    probe.cameraCut()
    let cut = try harness.draw(absent)
    guard cut.frame?.status == .noPrevious(.cameraCut), let cutMotion = cut.motion,
          cutMotion.allSatisfy({ $0 == 0 }) else { throw HistoryReferenceError.failed("cut output") }
    _ = try harness.draw(absent)
    harness.renderer.resetCamera()
    let reset = try harness.draw(absent)
    guard reset.frame?.status == .noPrevious(.cameraReset), let resetMotion = reset.motion,
          resetMotion.allSatisfy({ $0 == 0 }) else { throw HistoryReferenceError.failed("reset output") }
    let pending = try harness.encode(absent)
    probe.cameraCut()
    pending.commit(); pending.waitUntilCompleted()
    guard pending.status == .completed, !probe.finishPending(), probe.completedFrame == nil else {
        throw HistoryReferenceError.failed("pending cut restored stale history")
    }
    let afterPendingCut = try harness.draw(absent)
    guard afterPendingCut.frame?.status == .noPrevious(.cameraCut), let pendingMotion = afterPendingCut.motion,
          pendingMotion.allSatisfy({ $0 == 0 }) else { throw HistoryReferenceError.failed("pending cut output") }
    try harness.resize(width: 128, height: 128)
    let resized = try harness.draw(absent)
    guard resized.frame?.status == .noPrevious(.resize), let resizedMotion = resized.motion,
          resizedMotion.allSatisfy({ $0 == 0 }) else { throw HistoryReferenceError.failed("resize output") }
    print("Cut, reset, in-flight cut and resize produced exactly zero motion/history outputs.")

    let motionOnly = try MotionHarness(layout: layout, diagnostic: true, width: 1280, height: 720)
    let historyEnabled = try MotionHarness(layout: layout, diagnostic: true, width: 1280, height: 720,
                                           validateStaticHistory: true)
    let timingScene = StreetSimulation(layout: layout).snapshot
    var oldGPU: [Double] = [], newGPU: [Double] = [], oldCPU: [Double] = [], newCPU: [Double] = []
    var oldWall: [Double] = [], newWall: [Double] = []
    for i in 0..<130 {
        let pair: [(MotionHarness, Bool)] = i.isMultiple(of: 2) ? [(motionOnly, false), (historyEnabled, true)] : [(historyEnabled, true), (motionOnly, false)]
        for (h, enabled) in pair {
            let start = ProcessInfo.processInfo.systemUptime
            let command = try h.encode(timingScene)
            let encoded = ProcessInfo.processInfo.systemUptime
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, h.probe?.finishPending() == true else { throw HistoryReferenceError.failed("timed completion") }
            if i >= 10 {
                let gpu = (command.gpuEndTime - command.gpuStartTime) * 1000
                let cpu = (encoded - start) * 1000
                let wall = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if enabled { newGPU.append(gpu); newCPU.append(cpu); newWall.append(wall) }
                else { oldGPU.append(gpu); oldCPU.append(cpu); oldWall.append(wall) }
            }
        }
    }
    guard let a = FrameStatistics(milliseconds: oldGPU), let b = FrameStatistics(milliseconds: newGPU),
          let c = FrameStatistics(milliseconds: oldCPU), let d = FrameStatistics(milliseconds: newCPU),
          let e = FrameStatistics(milliseconds: oldWall), let f = FrameStatistics(milliseconds: newWall) else {
        throw HistoryReferenceError.failed("timing")
    }
    print("Equal 1280×720 synthetic scene, motion-only → depth/identity; 10 warmup pairs + 120 alternating measured pairs.")
    func report(_ name: String, _ old: FrameStatistics, _ new: FrameStatistics) {
        print(String(format: "%@ p50/p95 ms: %.4f/%.4f → %.4f/%.4f", name,
                     old.medianMilliseconds, old.p95Milliseconds, new.medianMilliseconds, new.p95Milliseconds))
    }
    report("GPU", a, b); report("CPU command + encode", c, d); report("CPU submission + GPU wait", e, f)
    if let directory = evidenceDirectory {
        func write(_ name: String, _ bytes: Data, expected: Int) throws {
            guard bytes.count == expected else { throw HistoryReferenceError.failed("evidence size for \(name)") }
            try bytes.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        let full = 256 * 256
        for (name, bytes, size) in [
            ("initial.rgba32f", firstMotion, full * 16), ("stationary.rgba32f", data, full * 16),
            ("move.rgba32f", movedMotion, full * 16), ("move-prev-id.r16u", secondMetadata.identity, full * 2),
            ("move-prev-depth.f32", secondMetadata.depth, full * 4), ("move-current-id.r16u", movedMetadata.identity, full * 2),
            ("move-current-depth.f32", movedMetadata.depth, full * 4), ("revealed.rgba32f", revealedMotion, full * 16),
            ("hidden.rgba32f", hiddenMotion, full * 16), ("occluder-prev-id.r16u", carMetadata.identity, full * 2),
            ("occluder-prev-depth.f32", carMetadata.depth, full * 4), ("occluder-current-id.r16u", revealedMetadata.identity, full * 2),
            ("occluder-current-depth.f32", revealedMetadata.depth, full * 4), ("wrong-id.rgba32f", wrongIdentityMotion, full * 16),
            ("corrupt-id.r16u", changedIdentity, full * 2), ("wrong-id-current.r16u", wrongIdentityMetadata.identity, full * 2),
            ("wrong-id-prev-depth.f32", readyMetadata.depth, full * 4), ("wrong-depth.rgba32f", wrongDepthMotion, full * 16),
            ("corrupt-depth.f32", corruptDepthMetadata.depth, full * 4), ("wrong-depth-prev-id.r16u", corruptDepthMetadata.identity, full * 2),
            ("wrong-depth-current-id.r16u", wrongDepthMetadata.identity, full * 2), ("cut.rgba32f", cutMotion, full * 16),
            ("reset.rgba32f", resetMotion, full * 16), ("resize.rgba32f", resizedMotion, 128 * 128 * 16)
        ] { try write(name, bytes, expected: size) }
        func writeColor(_ name: String, _ pixels: Data) throws {
            guard pixels.count == full * 4 else { throw HistoryReferenceError.failed("color evidence size") }
            var ppm = Data("P6\n256 256\n255\n".utf8)
            ppm.reserveCapacity(ppm.count + full * 3)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                ppm.append(pixels[i + 2]); ppm.append(pixels[i + 1]); ppm.append(pixels[i])
            }
            try ppm.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        }
        try writeColor("occluder-present.ppm", withCar.color)
        try writeColor("occluder-absent.ppm", revealed.color)
        func columns(_ matrix: simd_float4x4) -> [Float] { (0..<4).flatMap { c in (0..<4).map { r in matrix[c][r] } } }
        guard let oldMatrix = movedFrame.previousViewProjection else { throw HistoryReferenceError.failed("evidence matrix") }
        let manifest: [String: Any] = ["version": 1, "content": "original synthetic offscreen fixture",
            "dimensions": [256, 256], "resizeDimensions": [128, 128], "motionEncoding": "little-endian RGBA32Float",
            "identityEncoding": "little-endian R16Uint", "depthEncoding": "little-endian depth32Float",
            "rg": "previous minus current pixels, x right and y down", "b": "static projection available",
            "a": "reference depth and stable face identity eligibility, not certified temporal color history",
            "identity": "instance index * 6 + box face index + 1; zero is unsupported", "depthToleranceNormalized": 0.00001,
            "maxPreviousPixelCenterDistance": 0.125, "identityNeighborhood": [3, 3], "jitterPixels": [0, 0],
            "currentWorldToMetalClipColumns": columns(movedFrame.currentViewProjection),
            "previousWorldToMetalClipColumns": columns(oldMatrix)]
        let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: directory.appendingPathComponent("manifest.json"), options: .withoutOverwriting)
        print("Saved bounded synthetic history buffers to \(directory.path).")
    }
    print("History reference passed. Geometric eligibility only; no temporal color or presentation claim.")
}
