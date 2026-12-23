import AegisAssets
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
        let asset = try SkinnedMeshPack.bundledLab()
        let handle = SceneMeshResourceTable.Handle(rawValue: 1)
        guard let table = SceneMeshResourceTable([.init(handle: handle, mesh: asset.binding.mesh)]),
              let placement = BoxSceneSnapshot.MeshPlacement(translation: [0, 1.5, 0], resource: handle),
              let snapshot = BoxSceneSnapshot(eye: [0, 1.5, 4], target: [0, 1.5, 0],
                                              boxes: [], meshPlacements: [placement]),
              let bind = asset.clip.sample(at: 1) else { throw RenderError.resources }
        let extent: Float = 1.3
        let clip = asset.clip
        let initial = NativeStreetScene.SkinnedFrame(snapshot: snapshot, pose: bind)
        let skin = StreetMeshSkin(handle: handle, binding: asset.binding, framesInFlight: 3, budgetBytes: 8192)
        guard let scene = NativeStreetScene.stagingSkinned(meshTable: table, initialFrame: initial, skin: skin, update: { frame, input in
            if input.reset { return .init(frame: initial) {} }
            guard input.horizontal != 0 || input.action else { return nil }
            let rotation = frame.pose.locals[1].rotationXYZW
            let angle = 2 * atan2(rotation.z, rotation.w)
            let time = 1 + Double(angle / extent)
            let next = input.action ? (angle > 0 ? 0.25 : 1.75) : time + Double(input.horizontal) * input.elapsedSeconds
            guard let pose = clip.sample(at: next) else { return nil }
            return .init(frame: .init(snapshot: frame.snapshot, pose: pose)) {}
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
