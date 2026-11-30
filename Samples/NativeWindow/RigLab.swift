import AegisCore
import AegisMetal
import AegisPlatform
import simd

/// A synthetic jointed mesh driven by game-owned native input.
@MainActor
enum RigLab {
    static let layout = StreetLayout(footprint: Bounds([-8, 120], [8, 136]), buildings: [],
                                     playerStart: [0, 125], carStart: [0, 126], goal: [0, 130])

    static func scene() throws -> NativeStreetScene {
        let pivot: Float = -0.25
        guard let root = Skeleton.Transform(),
              let child = Skeleton.Transform(translation: [pivot, 0, 0]),
              let skeleton = Skeleton(id: 1, joints: [
                  .init(id: 1, parentIndex: nil, restLocal: root),
                  .init(id: 2, parentIndex: 0, restLocal: child)
              ], maximumJoints: 2) else { throw RenderError.resources }

        let columns: [Float] = [-0.85, pivot, 0.1, 0.8]
        let vertices = columns.flatMap { x in
            [-0.19 as Float, 0.19].map { y in SceneMesh.Vertex(position: [x, y, 0], normal: [0, 0, 1]) }
        }
        let indices: [UInt16] = [0, 2, 1, 1, 2, 3, 2, 4, 3, 3, 4, 5, 4, 6, 5, 5, 6, 7]
        let weights: [Float] = [0, 0, 0.25, 0.25, 0.65, 0.65, 1, 1]
        let influences = weights.compactMap {
            SkinBinding.Influences(jointIndices: [0, 1, 0, 0], weights: [1 - $0, $0, 0, 0])
        }
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        guard let material = SceneMesh.MetallicRoughness(metallic: 0.12, roughness: 0.65),
              let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: [0.8, 0.18, 0.045],
                                   metallicRoughness: material),
              let binding = SkinBinding(skeleton: skeleton, mesh: mesh, influences: influences),
              let table = SceneMeshResourceTable([.init(handle: handle, mesh: mesh)]),
              let placement = BoxSceneSnapshot.MeshPlacement(translation: [0, 1.5, 0], resource: handle),
              let snapshot = BoxSceneSnapshot(eye: [0, 1.5, 4], target: [0, 1.5, 0],
                                              boxes: [], meshPlacements: [placement]) else { throw RenderError.resources }
        let extent: Float = 1.3
        let half = extent / 2
        guard let start = Skeleton.Transform(translation: child.translation, rotationXYZW: [0, 0, -sin(half), cos(half)]),
              let end = Skeleton.Transform(translation: child.translation, rotationXYZW: [0, 0, sin(half), cos(half)]),
              let clip = SkeletalClip(skeleton: skeleton, durationSeconds: 2, tracks: [
                  .init(jointIndex: 1, keyframes: [
                      .init(timeSeconds: 0, transform: start),
                      .init(timeSeconds: 1, transform: child),
                      .init(timeSeconds: 2, transform: end)
                  ])
              ], maximumKeyframes: 3) else { throw RenderError.resources }
        let initial = NativeStreetScene.SkinnedFrame(snapshot: snapshot, pose: skeleton.restPose)
        let skin = StreetMeshSkin(handle: handle, binding: binding, framesInFlight: 3, budgetBytes: 8192)
        guard let scene = NativeStreetScene(meshTable: table, initialFrame: initial, skin: skin, update: { frame, input in
            if input.reset { return initial }
            guard input.horizontal != 0 || input.action else { return nil }
            let rotation = frame.pose.locals[1].rotationXYZW
            let angle = 2 * atan2(rotation.z, rotation.w)
            let time = 1 + Double(angle / extent)
            let next = input.action ? (angle > 0 ? 0.25 : 1.75) : time + Double(input.horizontal) * input.elapsedSeconds
            guard let pose = clip.sample(at: next) else { return nil }
            return .init(snapshot: frame.snapshot, pose: pose)
        }) else { throw RenderError.resources }
        return scene
    }

    static func verifyControls() throws -> [Double] {
        let session = NativeStreetSceneSession(scene: try scene())
        @MainActor func angle() throws -> Double {
            guard let pose = session.pose else { throw RenderError.resources }
            let rotation = pose.locals[1].rotationXYZW
            return Double(2 * atan2(rotation.z, rotation.w))
        }
        let initial = try angle()
        for _ in 0..<30 {
            session.advance(.init(elapsedSeconds: 1.0 / 60, horizontal: 1))
        }
        let scrubbed = try angle()
        session.advance(.init(elapsedSeconds: 0, action: true))
        let switched = try angle()
        session.advance(.init(elapsedSeconds: 0, reset: true))
        let reset = try angle()
        guard abs(scrubbed - 0.65) < 0.001, abs(switched + 0.975) < 0.001, reset == initial else {
            throw RenderError.badCommand("Rig clip controls did not produce expected poses")
        }
        return [initial, scrubbed, switched, reset]
    }
}
