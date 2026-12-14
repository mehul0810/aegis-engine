import AegisAssets
import AegisCore
import AegisMetal
import AegisPlatform
import Foundation
import simd

/// One playback per native lab session. Both the interactive view and the
/// offscreen replay submit the same frozen mesh, poses and camera.
@MainActor
final class RigPlayback {
    typealias Frame = NativeStreetScene.SkinnedFrame
    static let handle = SceneMeshResourceTable.Handle(rawValue: 1)
    let initial: RigMotion
    let skin: StreetMeshSkin
    let table: SceneMeshResourceTable
    let slow: Bool
    let light: ScenePointLight
    let warm: Bool
    private var clock = FixedStepClock()
    private var paused = false
    private var accepted: RigMotion
    private(set) var displayed: RigMotion

    static func exportWalk() throws -> Data {
        let rig = try RigMotion.skeleton()
        return try SkinnedMeshPack.encode(binding: RigFigure.binding(rig), clip: RigMotion.clip(.walk, rig: rig))
    }

    init(slow: Bool, curb: Bool, warm: Bool, imported: SkinnedMeshPack.Asset? = nil) throws {
        let motion = try RigMotion(curb: curb, walk: imported?.clip)
        let binding: SkinBinding
        if let imported {
            // The sole and palm landmarks belong to this exact mesh and bind layout.
            let author = try RigFigure.binding(motion.rig)
            guard imported.binding.mesh == author.mesh,
                  imported.binding.influences == author.influences else { throw RenderError.badCommand("Incompatible diagnostic binding") }
            binding = imported.binding
        } else {
            binding = try RigFigure.binding(motion.rig)
        }
        guard let table = SceneMeshResourceTable([.init(handle: Self.handle, mesh: binding.mesh)])
        else { throw RenderError.resources }
        guard let light = ScenePointLight(position: [1.30,2.05,2.46],
                linearColor: warm ? [1,0.49,0.21] : [0.36,0.72,1], range: 6, intensity: 6,
                region: Bounds([-8,-8],[8,8])) else { throw RenderError.resources }
        self.warm = warm
        self.light = light
        self.slow = slow
        initial = motion
        accepted = motion
        displayed = motion
        self.table = table
        skin = StreetMeshSkin(handle: Self.handle, binding: binding, framesInFlight: 3, budgetBytes: 2 * 1024 * 1024)
    }

    private func frame(_ motion: RigMotion) -> Frame? {
        let z = motion.travel
        guard let actor = BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: Self.handle,
                                                          actorID: .init(rawValue: 1)),
              let floor = BoxSceneSnapshot.Box(center: [0,-0.05,0], size: [20,0.1,20],
                                                linearColor: [0.24,0.27,0.30]),
              let wall = BoxSceneSnapshot.Box(center: [-2,3,0], size: [0.1,6,20],
                                               linearColor: [0.16,0.21,0.26]) else { return nil }
        guard let back = BoxSceneSnapshot.Box(center: [0,3,-3], size: [12,6,0.1],
                                               linearColor: [0.20,0.245,0.30]) else { return nil }
        var boxes = [floor, wall, back]
        if motion.curb {
            let h = RigMotion.rise
            guard let step = BoxSceneSnapshot.Box(center: [0, h/2, RigMotion.edge + 3], size: [8,h,6],
                                                   linearColor: [0.32,0.34,0.36]) else { return nil }
            boxes.append(step)
            if motion.sampleTime > 310 {
                let size = max(0.001, 0.055 * RigMotion.ease((motion.sampleTime - 310) / 20))
                guard let target = BoxSceneSnapshot.Box(center: RigMotion.handTarget, size: [size,2*size,size],
                                                        linearColor: [0.12,0.78,0.68]) else { return nil }
                boxes.append(target)
            }
        }
        for i in -4...8 {
            guard let mark = BoxSceneSnapshot.Box(center: [-0.6,motion.ground(Float(i) * 0.36) + 0.001,Float(i) * 0.36], size: [0.24,0.002,0.02],
                                                   linearColor: [0.84,0.72,0.49]) else { return nil }
            boxes.append(mark)
        }
        guard let view = BoxSceneSnapshot(eye: [2.45,1.34 + motion.elevation,z + 1.62],
                                         target: [0,0.92 + motion.elevation,z],
                                         boxes: boxes, meshPlacements: [actor]) else { return nil }
        return Frame(snapshot: view, pose: motion.pose)
    }

    private func advance(_ input: NativeStreetSceneInput) -> Frame? {
        if input.reset {
            clock.reset()
            paused = false
            accepted = initial
            displayed = initial
            return frame(initial)
        }
        if input.action { paused.toggle() }
        guard !paused, accepted.tick < RigMotion.end else { return nil }
        var time = clock
        let update = time.advance(elapsedSeconds: input.elapsedSeconds * (slow ? 0.5 : 1))
        guard update.status == .advanced else { return nil }
        var next = accepted
        do {
            for _ in 0..<update.fixedSteps { try next.step() }
            var render = next
            if update.interpolationAlpha > 0 { try render.step(fraction: update.interpolationAlpha) }
            guard let result = frame(render) else { return nil }
            clock = time
            accepted = next
            displayed = render
            return result
        } catch { return nil }
    }

    func scene() throws -> NativeStreetScene {
        guard let start = frame(initial),
              let scene = NativeStreetScene(meshTable: table, initialFrame: start, skin: skin,
                                            update: { [self] _, input in advance(input) })
        else { throw RenderError.resources }
        return scene
    }
}
