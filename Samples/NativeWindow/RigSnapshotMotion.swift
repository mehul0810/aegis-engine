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
        func target(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> any MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            desc.storageMode = .private
            desc.usage = [.renderTarget, usage]
            guard let result = device.makeTexture(descriptor: desc) else { throw failure }
            return result
        }
        let color = try target(.rgba16Float, scaler?.requiredInputUsage ?? [])
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float, scaler?.requiredDepthUsage ?? [])
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        let count = w * h
        guard let bytes = device.makeBuffer(length: count * 44, options: .storageModeShared) else { throw failure }
        var moving = [Int]()
        var number: UInt64 = 0
        func draw(_ pose: Skeleton.Pose, native: Bool = false, cut: UInt64 = 0,
                  reset: Bool = false, hold: Bool = false, capture: String? = nil) throws -> [SIMD4<Float16>] {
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
            let input = try pixels(offset: 0, size: count)
            if resolved != nil {
                let motion = bytes.contents().advanced(by: count * 8).assumingMemoryBound(to: SIMD2<Float16>.self)
                var changed = 0
                for i in 0..<count {
                    let magnitude = simd_length(SIMD2<Float>(motion[i]))
                    guard magnitude.isFinite else { throw failure }
                    if magnitude > 0.05 { changed += 1 }
                }
                guard reset || hold ? changed == 0 : changed >= 20 else { throw failure }
                moving.append(changed)
                let output = try pixels(offset: count * 12, size: count * 4)
                if let capture {
                    try writeWeatherCaptures([(capture + "-resolved", displayHDRPixels(output))], width: 2*w, height: 2*h)
                }
            }
            if let capture {
                try writeWeatherCaptures([(capture, displayHDRPixels(input))], width: w, height: h)
            }
            return input
        }
        let first = try draw(a.pose, reset: true, capture: "rig-72")
        let second = try draw(b.pose, capture: "rig-96")
        let changed = zip(first, second).reduce(0) { $0 + ($1.0 != $1.1 ? 1 : 0) }
        guard changed >= 100 else { throw failure }
        if scaler != nil {
            guard try draw(b.pose, hold: true) == second, try draw(a.pose, cut: 1, reset: true) == first,
                  try draw(b.pose, cut: 1) == second, try draw(b.pose, native: true) == second,
                  try draw(a.pose, cut: 1, reset: true) == first, try draw(b.pose, cut: 1) == second
            else { throw failure }
        }
        return SnapshotMotionReport(temporal: scaler == nil ? "unsupported" : "passed",
            vertices: binding.mesh.vertices.count, joints: binding.skeleton.joints.count,
            rendererBytes: renderer.logicalResourceByteCount, movingPixels: moving, changedPixels: changed,
            nativeParity: scaler == nil ? nil : true)
    }
}
