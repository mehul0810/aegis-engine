import AegisCore
import AegisMetal
import Foundation
import Metal
import MetalFX
import simd

extension RigLab {
    struct SnapshotMotionReport: Encodable {
        let temporal: String
        let vertices, joints, rendererBytes: Int
        let movingPixels: [Int]
        let changedPixels: Int
        let nativeParity: Bool?
        let movingCoverageErrors: Int?
        let faceComparisons: [FaceComparison]
    }

    struct FaceComparison: Encodable {
        let tick, litPixels, darkOutliers: Int

        // Fixed 1280x720 study only. Ignore dark details present within one
        // native pixel, so an eye or the silhouette isn't counted as a hole.
        init(tick: Int, native: Data, resolved: Data) throws {
            guard [72, 96].contains(tick), native.count == 1280 * 720 * 4,
                  resolved.count == native.count else { throw SnapshotLabSceneError.invalidFixture }
            let left = tick == 72 ? 716 : 670
            func luma(_ image: Data, _ x: Int, _ y: Int) -> Int {
                let i = (y * 1280 + x) * 4 // BGRA8, same display transform as the PNGs.
                return 2126 * Int(image[i + 2]) + 7152 * Int(image[i + 1]) + 722 * Int(image[i])
            }
            var lit = 0, dark = 0
            for y in 234..<262 {
                for x in left..<(left + 36) {
                    let center = luma(native, x, y)
                    if center > 48 * 10000 { lit += 1 }
                    var minimum = center
                    for dy in -1...1 {
                        for dx in -1...1 { minimum = min(minimum, luma(native, x + dx, y + dy)) }
                    }
                    if minimum - luma(resolved, x, y) >= 48 * 10000 { dark += 1 }
                }
            }
            self.tick = tick
            litPixels = lit
            darkOutliers = dark
        }
    }

    static func snapshotTargets(device: any MTLDevice, scale: Int,
                                colorUsage: MTLTextureUsage = [], depthUsage: MTLTextureUsage = []) throws -> MTLRenderPassDescriptor {
        guard scale == 1 || scale == 2 else { throw SnapshotLabSceneError.invalidFixture }
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                width: 640 * scale, height: 360 * scale, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.renderTarget, usage]
            guard let result = device.makeTexture(descriptor: desc) else { throw SnapshotLabSceneError.invalidFixture }
            return result
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = try target(.rgba16Float, colorUsage)
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float, depthUsage)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        return pass
    }

    /// Drive the generic snapshot path with the study's actual joint poses.
    /// Keep the camera and instance fixed so only deformation can cause motion.
    static func snapshotMotion(_ lab: RigPlayback) throws -> SnapshotMotionReport {
        let failure = SnapshotLabSceneError.invalidFixture
        let w = 640, h = 360
        let binding = lab.skin.binding
        guard let device = MTLCreateSystemDefaultDevice(),
              let a = try lab.seekFrame(to: 72), let b = try lab.seekFrame(to: 96),
              let id = SceneRenderIdentifier(rawValue: 1), let origin = WorldPosition(meters: .zero),
              let eye = WorldPosition(meters: SIMD3<Double>(a.snapshot.eye)),
              let placement = SceneRenderPose(position: origin, orientation: .identity),
              let limits = SceneSnapshotRendererBudget(maximumMeshes: 1, maximumInstances: 1,
                  maximumResourceBytes: 16 << 20, maximumTextures: 64, maximumDrawCalls: 512),
              let budget = SceneRenderSnapshotBudget(maximumViews: 1, maximumInstances: 1, maximumLogicalBytes: 65536)
        else { throw failure }
        let back = simd_normalize(a.snapshot.eye - a.snapshot.target)
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let basis = simd_float3x3(columns: (right, simd_cross(back, right), back))
        guard let orientation = SceneRenderOrientation(xyzw: simd_quatf(basis).vector),
              let projection = ScenePerspectiveProjection(verticalFieldOfViewRadians: .pi / 3,
                  aspectRatio: Float(w) / Float(h), nearPlaneMeters: 0.1, farPlaneMeters: 100),
              let light = SceneRenderDirectionalLight(directionTowardLight: [1, 1, 1], linearColor: [1, 0.94, 0.9], intensity: 3)
        else { throw failure }
        let camera = SceneCameraPose(position: eye, orientation: orientation)
        guard let view = SceneRenderView(identifier: id, previousCameraPose: camera, currentCameraPose: camera,
            projection: projection, worldOrigin: origin, maximumAxisOffsetMeters: 32, directionalLight: light)
        else { throw failure }
        let actor = SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: id,
                                        previousPose: placement, currentPose: placement)
        let renderer = try SceneSnapshotRenderer(device: device, color: .rgba16Float, staticMeshes: [],
            skinIdentifier: id, skin: binding, deformation: lab.skin.deformation, budget: limits)
        let scaler = MTLFXTemporalScalerDescriptor.supportsDevice(device)
            ? try HDRTemporalUpscalePass(device: device, inputWidth: w, inputHeight: h,
                outputWidth: w * 2, outputHeight: h * 2, maximumTextureBytes: 9 << 20) : nil
        let lowResolution = try snapshotTargets(device: device, scale: 1,
            colorUsage: scaler?.requiredInputUsage ?? [], depthUsage: scaler?.requiredDepthUsage ?? [])
        let count = w * h
        guard let bytes = device.makeBuffer(length: count * 44, options: .storageModeShared) else { throw failure }
        var moving = [Int]()
        var number: UInt64 = 0
        var coverageErrors: Int?
        var reconstructed = [Int: Data]()
        var faces = [FaceComparison]()
        func draw(_ pose: Skeleton.Pose, native: Bool = false, cut: UInt64 = 0,
                  reset: Bool = false, hold: Bool = false, capture: Int? = nil,
                  reference: MTLRenderPassDescriptor? = nil) throws -> [SIMD4<Float16>] {
            let pass = reference ?? lowResolution
            guard let color = pass.colorAttachments[0].texture else { throw failure }
            if !native { number += 1 }
            guard let scene = RenderSceneSnapshot(frameIdentifier: number, interpolationAlpha: 1,
                    views: [view], instances: [actor], budget: budget) else { throw failure }
            let frame = try renderer.beginFrame()
            defer { frame.abandon() }
            let resolved: (any MTLTexture)?
            if let scaler, !native {
                resolved = try renderer.encodeTemporal(snapshot: scene, viewIdentifier: id, pass: pass,
                    frame: frame, scaler: scaler, cameraCutEpoch: cut, skinPose: pose)
                guard scaler.lastReset == reset else { throw failure }
            } else {
                try renderer.encode(snapshot: scene, viewIdentifier: id, pass: pass, frame: frame, skinPose: pose)
                resolved = nil
            }
            try frame.withBlitCommandEncoder { blit in
                func read(_ image: any MTLTexture, _ offset: Int, _ stride: Int) {
                    blit.copy(from: image, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                        sourceSize: MTLSize(width: image.width, height: image.height, depth: 1),
                        to: bytes, destinationOffset: offset, destinationBytesPerRow: image.width * stride,
                        destinationBytesPerImage: image.width * image.height * stride)
                }
                read(color, 0, 8)
                if let scaler, let resolved {
                    read(scaler.motion, count * 8, 4)
                    read(resolved, count * 12, 8)
                }
            }
            try frame.submit()
            try frame.waitUntilCompleted()
            guard frame.status == .completed else { throw failure }
            func pixels(offset: Int, size: Int) throws -> [SIMD4<Float16>] {
                let start = bytes.contents().advanced(by: offset).assumingMemoryBound(to: SIMD4<Float16>.self)
                let values = Array(UnsafeBufferPointer(start: start, count: size))
                guard values.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
                      values.contains(where: { max($0.x, $0.y, $0.z) > 0.01 }) else { throw failure }
                return values
            }
            let input = try pixels(offset: 0, size: color.width * color.height)
            if resolved != nil {
                let motion = bytes.contents().advanced(by: count * 8).assumingMemoryBound(to: SIMD2<Float16>.self)
                var changed = 0, mismatches = 0
                for i in 0..<count {
                    let magnitude = simd_length(SIMD2<Float>(motion[i]))
                    guard magnitude.isFinite else { throw failure }
                    if magnitude > 0.05 { changed += 1 }
                    // On this jump the entire lit figure moves against black.
                    if capture == 96 {
                        let p = input[i]
                        if (max(p.x, p.y, p.z) > 0) != (magnitude > 0.05) { mismatches += 1 }
                    }
                }
                guard reset || hold ? changed == 0 : changed >= 20 else { throw failure }
                if capture == 96 { coverageErrors = mismatches }
                moving.append(changed)
                let output = try pixels(offset: count * 12, size: count * 4)
                if let capture {
                    let image = displayHDRPixels(output)
                    reconstructed[capture] = image
                    try writeWeatherCaptures([("rig-\(capture)-resolved", image)], width: 2*w, height: 2*h)
                }
            }
            if let capture {
                let image = displayHDRPixels(input)
                let suffix = reference == nil ? "" : "-native"
                if reference != nil, let candidate = reconstructed.removeValue(forKey: capture) {
                    faces.append(try FaceComparison(tick: capture, native: image, resolved: candidate))
                }
                try writeWeatherCaptures([("rig-\(capture)" + suffix, image)], width: color.width, height: color.height)
            }
            return input
        }
        let first = try draw(a.pose, reset: true, capture: 72)
        let second = try draw(b.pose, capture: 96)
        let changed = zip(first, second).reduce(0) { $0 + ($1.0 != $1.1 ? 1 : 0) }
        guard changed >= 100 else { throw failure }
        if scaler != nil {
            guard try draw(b.pose, hold: true) == second, try draw(a.pose, cut: 1, reset: true) == first,
                  try draw(b.pose, cut: 1) == second, try draw(b.pose, native: true) == second,
                  try draw(a.pose, cut: 1, reset: true) == first, try draw(b.pose, cut: 1) == second
            else { throw failure }
            // Only after all history checks. Direct skin draws replace the pose generation.
            let reference = try snapshotTargets(device: device, scale: 2)
            _ = try draw(a.pose, native: true, capture: 72, reference: reference)
            _ = try draw(b.pose, native: true, capture: 96, reference: reference)
            guard faces.count == 2, faces.allSatisfy({ $0.litPixels >= 200 }) else { throw failure }
        }
        let passed = coverageErrors == 0 && faces.allSatisfy { $0.darkOutliers == 0 }
        return SnapshotMotionReport(temporal: scaler == nil ? "unsupported" : (passed ? "passed" : "rejected"),
            vertices: binding.mesh.vertices.count, joints: binding.skeleton.joints.count,
            rendererBytes: renderer.logicalResourceByteCount, movingPixels: moving, changedPixels: changed,
            nativeParity: scaler == nil ? nil : true, movingCoverageErrors: coverageErrors, faceComparisons: faces)
    }
}
