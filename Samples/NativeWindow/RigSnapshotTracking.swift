import AegisCore
import AegisMetal
import CryptoKit
import Foundation
import Metal
import MetalFX
import simd

/// Offscreen only. Separate renderers keep the direct references and
/// the two temporal histories independent. Reuse targets after each wait.
@MainActor
private struct RigTrackingCapture {
    typealias Reference = RigTrackingReference
    typealias Pixel = Reference.Pixel
    static let count = Reference.count
    let native, input: MTLRenderPassDescriptor
    let staging: any MTLBuffer

    init(device: any MTLDevice, baseline: HDRTemporalUpscalePass, candidate: HDRTemporalUpscalePass) throws {
        input = try RigLab.snapshotTargets(device: device, scale: 1,
            colorUsage: [baseline.requiredInputUsage, candidate.requiredInputUsage],
            depthUsage: [baseline.requiredDepthUsage, candidate.requiredDepthUsage])
        native = try RigLab.snapshotTargets(device: device, scale: 2)
        // Two full HDR images plus input velocity, depth and color at 1/4 area.
        guard let buffer = device.makeBuffer(length: Self.count * 20, options: .storageModeShared)
        else { throw SceneSnapshotRendererError.resourceAllocation }
        staging = buffer
    }

    private func copy(_ image: any MTLTexture, offset: Int, stride: Int, frame: SceneSnapshotFrame) throws {
        let row = image.width * stride, length = row * image.height
        guard offset + length <= staging.length else { throw SnapshotLabSceneError.invalidFixture }
        try frame.withBlitCommandEncoder {
            $0.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                sourceSize: MTLSize(width: image.width, height: image.height, depth: 1), to: staging,
                destinationOffset: offset, destinationBytesPerRow: row, destinationBytesPerImage: length)
        }
    }

    private func finish(_ frame: SceneSnapshotFrame) throws -> Double {
        try frame.submit()
        try frame.waitUntilCompleted()
        guard frame.status == .completed, frame.gpuStartTime > 0, frame.gpuEndTime > frame.gpuStartTime
        else { throw SnapshotLabSceneError.invalidFixture }
        return 1000 * (frame.gpuEndTime - frame.gpuStartTime)
    }

    private func pixels(offset: Int = 0) throws -> [Pixel] {
        let p = staging.contents().advanced(by: offset).assumingMemoryBound(to: Pixel.self)
        let image = Array(UnsafeBufferPointer(start: p, count: Self.count))
        guard image.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
              image.contains(where: { max($0.x, $0.y, $0.z) > 0.01 }) else { throw SnapshotLabSceneError.invalidFixture }
        return image
    }

    func direct(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer, pose: Skeleton.Pose?) throws
        -> (depth: [Float], color: [Pixel]?, gpu: Double) {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        if let pose {
            guard let color = native.colorAttachments[0].texture else { throw SnapshotLabSceneError.invalidFixture }
            try renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID, pass: native,
                                frame: frame, skinPose: pose)
            try copy(color, offset: 0, stride: 8, frame: frame)
        } else {
            try renderer.encode(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID, pass: native, frame: frame)
        }
        guard let depth = native.depthAttachment.texture else { throw SnapshotLabSceneError.invalidFixture }
        try copy(depth, offset: Self.count * 8, stride: 4, frame: frame)
        let duration = try finish(frame)
        let data = staging.contents().advanced(by: Self.count * 8).assumingMemoryBound(to: Float.self)
        let values = Array(UnsafeBufferPointer(start: data, count: Self.count))
        guard values.allSatisfy({ (0...1).contains($0) }) else { throw SnapshotLabSceneError.invalidFixture }
        return try (values, pose == nil ? nil : pixels(), duration)
    }

    struct Reconstruction {
        let image: [Pixel]
        let masked: [Pixel]?
        let vectors: [SIMD2<Float16>]
        let depth: [Float]
        let inputDigest: SHA256.Digest
        let rasterDigest: SHA256.Digest
        let moving: Int
        let gpu: Double
    }

    func temporal(_ snapshot: RenderSceneSnapshot, renderer: SceneSnapshotRenderer, pose: Skeleton.Pose,
                  scaler: HDRTemporalUpscalePass, jitter: SIMD2<Float>, epoch: UInt64, reset: Bool,
                  currentOnly: Bool = false) throws
        -> Reconstruction {
        let frame = try renderer.beginFrame()
        defer { frame.abandon() }
        let output = try renderer.encodeTemporal(snapshot: snapshot, viewIdentifier: SnapshotLabScene.viewID,
            pass: input, frame: frame, scaler: scaler, cameraCutEpoch: epoch, skinPose: pose, jitter: jitter,
            reset: currentOnly)
        guard scaler.lastReset == (reset || currentOnly), let depth = input.depthAttachment.texture,
              let color = input.colorAttachments[0].texture else { throw SnapshotLabSceneError.invalidFixture }
        try copy(output, offset: 0, stride: 8, frame: frame)
        if let raw = scaler.uncorrectedOutput {
            try copy(raw, offset: Self.count * 8, stride: 8, frame: frame)
        }
        try copy(scaler.motion, offset: Self.count * 16, stride: 4, frame: frame)
        try copy(depth, offset: Self.count * 17, stride: 4, frame: frame)
        try copy(color, offset: Self.count * 18, stride: 8, frame: frame)
        let duration = try finish(frame)
        let start = staging.contents().advanced(by: Self.count * 16)
        let velocity = start.assumingMemoryBound(to: SIMD2<Float16>.self)
        let z = start.advanced(by: Self.count).assumingMemoryBound(to: Float.self)
        var moving = 0
        for i in 0..<(Self.count / 4) {
            let magnitude = simd_length(SIMD2<Float>(velocity[i]))
            guard magnitude.isFinite, (0...1).contains(z[i]) else { throw SnapshotLabSceneError.invalidFixture }
            if currentOnly && velocity[i] != .zero { throw SnapshotLabSceneError.invalidFixture }
            if magnitude > 0.05 { moving += 1 }
        }
        guard (reset || currentOnly) ? moving == 0 : moving >= 20 else { throw SnapshotLabSceneError.invalidFixture }
        let vectors = Array(UnsafeBufferPointer(start: velocity, count: Self.count / 4))
        let masked = try scaler.uncorrectedOutput.map { _ in try pixels(offset: Self.count * 8) }
        let samples = Array(UnsafeBufferPointer(start: z, count: Self.count / 4))
        let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: start, count: Self.count * 4))
        // Reset clears motion. Compare just the packed depth and HDR input planes.
        let raster = SHA256.hash(data: UnsafeRawBufferPointer(start: z, count: Self.count * 3))
        return try Reconstruction(image: pixels(), masked: masked, vectors: vectors, depth: samples,
                                  inputDigest: digest, rasterDigest: raster, moving: moving, gpu: duration)
    }
}

extension RigLab {
    struct TrackingReport: Encodable {
        let temporal: String
        let correctionMethod: String
        let masked: String
        let corrected: String
        let rendererBytes: Int
        let cameraMeters: Double
        let comparison: RigTrackingReference.Comparison
        let shadow: RigShadowReference?
        let movingPixels: [Int]
        let nativeGPUms, baselineGPUms, correctedGPUms: [Double]
    }

    static func snapshotTracking(_ lab: RigPlayback, shadow: Bool) throws -> TrackingReport? {
        let failure = SnapshotLabSceneError.invalidFixture
        guard let device = MTLCreateSystemDefaultDevice() else { throw failure }
        guard #available(macOS 14.4, *), MTLFXTemporalScalerDescriptor.supportsDevice(device) else { return nil }
        let baseline = try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20)
        func lightingScaler() throws -> HDRTemporalUpscalePass {
            try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
                outputWidth: 1280, outputHeight: 720, reactive: false, depthReactivity: true,
                localCorrection: true, planarLighting: true, maximumTextureBytes: 17 << 20)
        }
        let candidate: HDRTemporalUpscalePass
        do {
            candidate = try lightingScaler()
        } catch HDRTemporalUpscalePass.Failure.unsupported { return nil }
        let capture = try RigTrackingCapture(device: device, baseline: baseline, candidate: candidate)
        let storefront = try WeatherStorefront.meshes()
        guard !lab.fixed, let id = SceneRenderIdentifier(rawValue: 1),
              let limits = SceneSnapshotRendererBudget(maximumMeshes: 4, maximumInstances: 4,
                  maximumResourceBytes: 32 << 20, maximumTextures: 96, maximumDrawCalls: 512),
              let sky = SnapshotLabScene.weatherAtmosphere(0, waterFilm: false)
        else { throw failure }
        guard let coverage = SceneSnapshotSkinShadow(radiusMeters: 2, centerOffsetMeters: [0,0.9,0])
        else { throw failure }
        func renderer(_ enabled: Bool) throws -> SceneSnapshotRenderer {
            try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: storefront,
                skinIdentifier: id, skin: lab.skin.binding, deformation: lab.skin.deformation,
                skinShadow: enabled ? coverage : nil, budget: limits)
        }
        let reference = try renderer(shadow), control = try renderer(shadow), corrected = try renderer(shadow)
        let unshadowed = shadow ? try renderer(false) : nil
        // Direct poses break temporal continuity. Give the comparison its own
        // unshadowed renderer and an ordinary scaler identical to the baseline.
        let clearHistory = shadow ? try renderer(false) : nil
        let clearScaler = shadow ? try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20) : nil
        // Match both stages of the candidate against their own unshadowed history.
        let clearCandidate = shadow ? try renderer(false) : nil
        let clearCandidateScaler = shadow ? try lightingScaler() : nil
        // Only the direct renderers can be reused without disturbing a history.
        // Both controls explicitly discard the shared scaler's preceding frame.
        let resetScaler = shadow ? try HDRTemporalUpscalePass(device: device, inputWidth: 640, inputHeight: 360,
            outputWidth: 1280, outputHeight: 720, maximumTextureBytes: 9 << 20) : nil
        var shadowReport = shadow ? RigShadowReference() : nil
        // Rotate the entire level walk and follow camera to travel parallel to the shop.
        let turn = simd_quatf(angle: -.pi/2, axis: [0, 1, 0])
        let offset = SIMD3<Float>(1, 0, 0)
        let course = RigPlayback.courseEye(fixed: false, travel: 0, elevation: 0)
        let back = simd_normalize(turn.act(course - [0, 0.92, 0]))
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let axes = simd_float3x3(columns: (right, simd_cross(back, right), back))
        guard let orientation = SceneRenderOrientation(xyzw: simd_quatf(axes).vector),
              let root = WorldPosition(meters: SIMD3<Double>(offset)),
              let heading = SceneRenderOrientation(xyzw: turn.vector),
              let pose = SceneRenderPose(position: root, orientation: heading) else { throw failure }
        let actor = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                        previousPose: pose, currentPose: pose)
        let phases: [SIMD2<Float>] = [[0,-0.167],[-0.25,0.167],[0.25,-0.389],[-0.375,-0.056],
                                      [0.125,0.278],[-0.125,-0.278],[0.375,0.056],[-0.4375,0.389]]
        var comparison = RigTrackingReference.Comparison()
        var previous: RigTrackingReference?
        var firstPair = [[SHA256.Digest]]()
        var moving = [Int](), nativeTimes = [Double](), controlTimes = [Double](), correctedTimes = [Double]()
        var distance = 0.0
        var motion = lab.initial
        for _ in 0..<72 { try motion.step() }
        let start = motion
        for n in 0..<19 {
            let cut = n == 17
            if cut { motion = start }
            else if n > 0 { try motion.step() }
            guard let sample = lab.frame(motion),
                  let eye = WorldPosition(meters: SIMD3<Double>(turn.act(sample.snapshot.eye) + offset))
            else { throw failure }
            let camera = SceneCameraPose(position: eye, orientation: orientation)
            func scene(_ actor: SceneRenderInstance?) throws -> RenderSceneSnapshot {
                guard let snapshot = WeatherStorefront.snapshot(viewID: SnapshotLabScene.viewID, aspect: 16/9,
                    frame: UInt64(n+1), sky: sky, masked: true, night: false, approach: 0, rain: nil,
                    panels: true, glazed: false, bounce: true, trackingCamera: camera, actor: actor)
                else { throw failure }
                return snapshot
            }
            let snapshot = try scene(actor)
            guard let atmosphere = snapshot.atmospheres[SnapshotLabScene.viewID], atmosphere.usesHazeBackground else { throw failure }
            let clear = sceneBackground(atmosphere, fallback: MTLClearColorMake(0, 0, 0, 1))
            capture.input.colorAttachments[0].clearColor = clear
            capture.native.colorAttachments[0].clearColor = clear
            let jitter = phases[(motion.tick - 72) % phases.count]
            let reset = n == 0 || cut
            let epoch: UInt64 = n < 17 ? 0 : 1
            let plain = try capture.temporal(snapshot, renderer: control, pose: sample.pose,
                scaler: baseline, jitter: jitter, epoch: epoch, reset: reset)
            let result = try capture.temporal(snapshot, renderer: corrected, pose: sample.pose,
                scaler: candidate, jitter: jitter, epoch: epoch, reset: reset)
            guard let masked = result.masked, plain.inputDigest == result.inputDigest else { throw failure }
            var clearOutput: RigTrackingCapture.Reconstruction?
            var clearMasked: [RigTrackingReference.Pixel]?
            var clearCorrected: [RigTrackingReference.Pixel]?
            if let clearHistory, let clearScaler, let clearCandidate, let clearCandidateScaler {
                let other = try capture.temporal(snapshot, renderer: clearHistory, pose: sample.pose,
                    scaler: clearScaler, jitter: jitter, epoch: epoch, reset: reset)
                guard other.depth == plain.depth, other.vectors == plain.vectors else { throw failure }
                let paired = try capture.temporal(snapshot, renderer: clearCandidate, pose: sample.pose,
                    scaler: clearCandidateScaler, jitter: jitter, epoch: epoch, reset: reset)
                guard paired.inputDigest == other.inputDigest, let raw = paired.masked else { throw failure }
                clearMasked = raw
                clearCorrected = paired.image
                clearOutput = other
            }
            if n < 2 || n >= 17 {
                func digest<T>(_ values: [T]) -> SHA256.Digest {
                    values.withUnsafeBytes { SHA256.hash(data: $0) }
                }
                var hashes = [digest(plain.image), digest(masked), digest(result.image), result.inputDigest]
                if let clearOutput { hashes += [digest(clearOutput.image), clearOutput.inputDigest] }
                if let clearMasked, let clearCorrected { hashes += [digest(clearMasked), digest(clearCorrected)] }
                if n < 2 { firstPair.append(hashes) }
                else if hashes != firstPair[n-17] { throw failure }
            }
            var currentPair: RigShadowReference.ResetPair?
            if let resetScaler, let unshadowed, let clearOutput {
                func current(_ renderer: SceneSnapshotRenderer, matching history: RigTrackingCapture.Reconstruction)
                    throws -> [RigTrackingReference.Pixel] {
                    let output = try capture.temporal(snapshot, renderer: renderer, pose: sample.pose,
                        scaler: resetScaler, jitter: jitter, epoch: epoch, reset: reset, currentOnly: true)
                    guard output.rasterDigest == history.rasterDigest else { throw failure }
                    if reset {
                        let identical = output.image.withUnsafeBytes { actual in
                            history.image.withUnsafeBytes { actual.elementsEqual($0) }
                        }
                        guard identical else { throw failure }
                    }
                    return output.image
                }
                currentPair = try .init(shadowed: current(reference, matching: plain),
                                        clear: current(unshadowed, matching: clearOutput))
            }
            moving.append(result.moving)
            guard n < 17 else { continue }
            let empty = try capture.direct(scene(nil), renderer: reference, pose: nil)
            let direct = try capture.direct(snapshot, renderer: reference, pose: sample.pose)
            guard let image = direct.color else { throw failure }
            let current = RigTrackingReference(camera: camera, depth: direct.depth, empty: empty.depth)
            let captureTick = n == 0 || n == 8 || n == 16
            let prefix = "walk-\(motion.tick)-"
            if let unshadowed {
                let pair = try capture.direct(snapshot, renderer: unshadowed, pose: sample.pose)
                guard let original = pair.color, let clearOutput, let clearMasked, let clearCorrected, let currentPair else { throw failure }
                try shadowReport?.measure(reference: current, view: snapshot.views[0], motion: motion,
                    skin: lab.skin.binding, volume: lab.skin.deformation == .rigidDualQuaternion,
                    turn: turn, offset: offset, control: original, controlDepth: pair.depth, gpu: pair.gpu,
                    native: image, baseline: plain.image, masked: masked, corrected: result.image,
                    unshadowed: clearOutput.image, clearMasked: clearMasked,
                    clearCorrected: clearCorrected, resetPair: currentPair)
                if captureTick {
                    try writeWeatherCaptures([(prefix + "unshadowed-masked", displayHDRPixels(clearMasked)),
                                              (prefix + "unshadowed-corrected", displayHDRPixels(clearCorrected)),
                                              (prefix + "unshadowed", displayHDRPixels(original)),
                                              (prefix + "unshadowed-baseline", displayHDRPixels(clearOutput.image)),
                                              (prefix + "reset", displayHDRPixels(currentPair.shadowed)),
                                              (prefix + "unshadowed-reset", displayHDRPixels(currentPair.clear))],
                        width: RigTrackingReference.width, height: RigTrackingReference.height)
                }
            }
            try current.verifyHorizon(atmosphere.linearHazeColor, native: image, outputs: [plain.image, masked, result.image])
            if let previous {
                let step = simd_distance(eye.meters, previous.camera.position.meters)
                guard step > 0 else { throw failure }
                distance += step
                try current.measure(previous: previous, projection: snapshot.views[0].projection, native: image,
                    baseline: plain.image, masked: masked, corrected: result.image,
                    vectors: result.vectors, inputDepth: result.depth, jitter: jitter, comparison: &comparison)
                nativeTimes.append(direct.gpu)
                controlTimes.append(plain.gpu)
                correctedTimes.append(result.gpu)
            }
            if captureTick {
                try writeWeatherCaptures([("native", image), ("baseline", plain.image), ("masked", masked),
                    ("corrected", result.image)].map { (prefix + $0.0, displayHDRPixels($0.1)) },
                    width: RigTrackingReference.width, height: RigTrackingReference.height)
            }
            previous = current
        }
        guard distance >= 0.15, comparison.actorCounts.count == 16 else { throw failure }
        return TrackingReport(temporal: "measured",
            correctionMethod: shadow ? "shadow-guided-planar-2x-v2" : "planar-lighting-2x-v1",
            masked: comparison.verdict(corrected: false),
            corrected: comparison.verdict(corrected: true), rendererBytes: reference.logicalResourceByteCount,
            cameraMeters: distance, comparison: comparison, shadow: shadowReport, movingPixels: moving,
            nativeGPUms: nativeTimes, baselineGPUms: controlTimes, correctedGPUms: correctedTimes)
    }
}
