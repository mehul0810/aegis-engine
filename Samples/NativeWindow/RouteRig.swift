import AegisAssets
import AegisCore
import AegisMetal
import Metal
import simd

/// Bake nine samples once for the immutable snapshot table. This is a diagnostic,
/// not a per-frame GPU-to-CPU transfer path for production animation.
struct RouteRig {
    let meshes: [SceneRenderMesh]
    let pose: SceneRenderPose

    init(base: WorldPosition, device: any MTLDevice) throws {
        let asset = try SkinnedMeshPack.bundledLab()
        let skin = asset.binding, skeleton = skin.skeleton
        guard skeleton.joints.count == 2, skin.mesh.vertices.count == 8,
              let position = base.offset(by: [1.2, 1.05, -5.75]),
              let pose = SceneRenderPose(position: position, orientation: .identity),
              let queue = device.makeCommandQueue() else { throw RenderError.badCommand("Invalid lab rig or device") }
        self.pose = pose
        let rest = skeleton.joints[1].restLocal
        guard let raised = Skeleton.Transform(translation: rest.translation,
            rotationXYZW: simd_quatf(angle: 1, axis: [0, 0, 1]).vector) else { throw RenderError.badCommand("Invalid raised transform") }
        let track = SkeletalClip.Track(jointIndex: 1, keyframes: [
            .init(timeSeconds: 0, transform: rest), .init(timeSeconds: 1, transform: raised)
        ])
        guard SkeletalClip(skeleton: skeleton, durationSeconds: 0.5, tracks: [track], maximumKeyframes: 2) == nil,
              let lift = SkeletalClip(skeleton: skeleton, durationSeconds: 1, tracks: [track], maximumKeyframes: 2),
              let a = asset.clip.sample(at: 0.25), let b = lift.sample(at: 1)
        else { throw RenderError.badCommand("Clip rejection or recovery failed") }
        let pass = try SkinDeformationPass(skin: skin, queue: queue, framesInFlight: 1, budgetBytes: 8192)
        meshes = try (0...8).map { step in
            guard let blend = skeleton.blendedPose(from: a, to: b, weight: Float(step) / 8),
                  let command = queue.makeCommandBuffer() else { throw RenderError.badCommand("Rig blend failed") }
            let output = try pass.encode(pose: blend, slot: 0, command: command)
            command.commit()
            command.waitUntilCompleted()
            guard command.status == .completed else { throw RenderError.badCommand("Rig deformation failed") }
            let buffer = output.vertices.contents().assumingMemoryBound(to: SkinDeformationPass.Vertex.self)
            let vertices = skin.mesh.vertices.indices.map { i in
                let v = buffer[i]
                let normal = SIMD3<Float>(v.normal.x, v.normal.y, v.normal.z)
                return SceneMesh.Vertex(position: [v.point.x, v.point.y, v.point.z],
                                        normal: simd_normalize(normal), uv: skin.mesh.vertices[i].uv)
            }
            guard let mesh = SceneMesh(vertices: vertices, indices: skin.mesh.indices,
                                       materials: skin.mesh.materials, submeshes: skin.mesh.submeshes)
            else { throw RenderError.badCommand("Invalid deformed mesh") }
            return SceneRenderMesh(identifier: SceneRenderIdentifier(rawValue: UInt64(20 + step))!, mesh: mesh)
        }
        guard meshes[0].mesh.vertices != meshes[4].mesh.vertices,
              meshes[4].mesh.vertices != meshes[8].mesh.vertices else { throw RenderError.badCommand("Rig poses are identical") }
    }

    func instance(tick: Int) -> SceneRenderInstance {
        let id = SceneRenderIdentifier(rawValue: 120)!
        let step = min(tick / 2, max(0, 32 - tick) / 2)
        return SceneRenderInstance(identifier: id, entityIdentifier: id, meshIdentifier: meshes[step].identifier,
                                   previousPose: pose, currentPose: pose)
    }
}
