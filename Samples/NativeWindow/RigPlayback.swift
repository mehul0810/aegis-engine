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
    // One live ring and one independent readback probe. Upload serially.
    static let ringLimit = 2 * 1024 * 1024
    let skinLedger = ResourceResidencyBudget(limits: ResourceResidencyBudgetLimits(
        maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: ringLimit,
        maximumResidentEstimatedBytes: 2 * ringLimit, maximumInFlightRetirementEstimatedBytes: 0,
        maximumTotalEstimatedBytes: 3 * ringLimit, maximumTotalLogicalBytes: 3 * ringLimit,
        maximumLiveLeaseCount: 3)!)
    let table: SceneMeshResourceTable
    let neighbor: RigNeighbor.Poses?
    let slow: Bool
    let light: ScenePointLight
    let lighting: RigLighting?
    var colorPath: NativeStreetColorPath {
        lighting.map { .pbrNeutral(exposure: $0.exposure) } ?? .directSDR
    }
    let warm: Bool
    let fixed: Bool
    let study: Bool
    let portrait: Bool
    let portraitFit: RigFace?
    static let rampHandle = SceneMeshResourceTable.Handle(rawValue: 2)
    private var clock = FixedStepClock()
    private var paused = false
    private var accepted: RigMotion
    private(set) var displayed: RigMotion

    nonisolated static func courseEye(fixed: Bool, travel: Float, elevation: Float) -> SIMD3<Float> {
        fixed ? [3.1,1.47,2.32] : [2.45,1.34 + elevation,travel + 1.62]
    }

    static func exportWalk(includeBody: Bool, longLegs: Bool) throws -> Data {
        let source = try RigMotion.skeleton()
        let original = try RigMotion.clip(.walk, rig: source)
        let rig = try longLegs ? RigMotion.skeleton(longLegs: true) : source
        let binding = try RigFigure.binding(rig)
        let clip = try longLegs ? RigMotion.transfer(original, to: rig) : original
        if includeBody {
            let body = try RigMotion.diagnosticBody(rig, grip: nil)
            let bytes = try SkinnedMeshPack.encode(binding: binding, clip: clip, body: body)
            let cooked = try SkinnedMeshPack.decode(bytes)
            // Compare both endpoints and 15 interior poses before publishing any bytes.
            for step in 0...16 {
                let time = clip.durationSeconds * Double(step) / 16
                guard let sourcePose = clip.sample(at: time), let reference = body.sampleWithSegments(sourcePose),
                      let cookedPose = cooked.clip.sample(at: time), let sample = cooked.body?.sampleWithSegments(cookedPose),
                      sample.segments.elementsEqual(reference.segments, by: { a, b in
                          a.jointID == b.jointID && a.kilograms == b.kilograms &&
                              simd_distance(a.centerMetres, b.centerMetres) <= 1e-5
                      }),
                      let errors = sample.sample.landmarkErrors(from: reference.sample),
                      errors.allSatisfy({ $0.distanceMetres <= 1e-5 && $0.axisAngleRadians <= 1e-5 })
                else { throw RenderError.badCommand("Walk body round trip failed at sample \(step)") }
            }
            return bytes
        }
        return try SkinnedMeshPack.encode(binding: binding, clip: clip)
    }

    init(slow: Bool, curb: Bool, warm: Bool, fixed: Bool, course: RigMotion.Course,
         volume: Bool, longLegs: Bool, weightShift: Bool, doubleSupport: Bool,
         reaction: Bool, study: Bool, portrait: Bool,
         performance: Bool, phonemes: Bool, secondary: Bool, surfaces: Bool = false, tailored: Bool = false, humanLight: Bool = false,
         face: RigFace.Shape? = nil, lighting: RigLighting?, social: Bool, diffusion: Bool, grip: RigGrip? = nil, cup: Bool = false, imported: SkinnedMeshPack.Asset? = nil) throws {
        self.lighting = lighting
        self.fixed = fixed
        self.study = study
        self.portrait = portrait
        if let face {
            guard tailored, humanLight, performance, let lighting else { throw RenderError.resources }
            portraitFit = try RigFace(shape: face, illumination: lighting.ambientLevel)
        } else {
            portraitFit = nil
        }
        var motion = try RigMotion(curb: curb, course: course, longLegs: longLegs, reaction: reaction,
                                   performance: performance, phonemes: phonemes, secondary: secondary, face: portraitFit,
                                   fixed: fixed, social: social, grip: grip, cup: cup, walk: imported?.clip,
                                   packedBody: imported?.body, weightShift: weightShift, doubleSupport: doubleSupport)
        let binding: SkinBinding
        if let imported {
            // The sole and palm landmarks belong to this exact mesh and bind layout.
            let transferLegacy = longLegs && imported.body == nil
            let author = try RigFigure.binding(transferLegacy ? RigMotion.skeleton() : motion.rig)
            guard imported.binding.mesh == author.mesh,
                  imported.binding.influences == author.influences else { throw RenderError.badCommand("Incompatible diagnostic binding") }
            binding = try transferLegacy ? RigFigure.binding(motion.rig) : imported.binding
        } else {
            let base = try RigFigure.binding(motion.rig, study: study, grip: grip,
                                             wetness: lighting?.wetness ?? 0, layered: surfaces, tailored: tailored,
                                             humanLight: humanLight, face: portraitFit)
            if surfaces {
                let detail = try RigMovingSurfaces(figure: base, initial: motion.pose, tailored: tailored)
                motion.surfaces = detail
                binding = detail.skin
            } else { binding = base }
        }
        var entries = [SceneMeshResourceTable.Entry(handle: Self.handle, mesh: binding.mesh)]
        if cup {
            entries.append(.init(handle: RigCup.fine, mesh: try RigCup.mesh(sides: 48)))
            entries.append(.init(handle: RigCup.coarse, mesh: try RigCup.mesh(sides: 16)))
        }
        let startEye = Self.courseEye(fixed: fixed, travel: 0, elevation: 0)
        neighbor = try social ? RigNeighbor.Poses(eye: startEye) : nil
        if let neighbor { entries += neighbor.entries }
        if course == .ramp {
            let points: [SIMD3<Float>] = [[-4,0,-3],[-4,0,6],[4,0,6],[4,0,-3]]
            let vertices = points.map {
                SceneMesh.Vertex(position: [$0.x, motion.ground($0.z), $0.z], normal: motion.tilt.act(RigMotion.y))
            }
            guard let ramp = SceneMesh(vertices: vertices, indices: [0,1,2,0,2,3], linearColor: [0.24,0.27,0.30])
            else { throw RenderError.resources }
            entries.append(.init(handle: Self.rampHandle, mesh: ramp))
        }
        guard let table = SceneMeshResourceTable(entries)
        else { throw RenderError.resources }
        guard let light = ScenePointLight(position: [1.30,2.05,2.46],
                linearColor: warm ? [1,0.49,0.21] : [0.36,0.72,1], range: 6, intensity: 6,
                region: Bounds([-8,-8],[8,8])) else { throw RenderError.resources }
        self.warm = warm
        self.light = lighting?.key ?? light
        self.slow = slow
        initial = motion
        accepted = motion
        displayed = motion
        self.table = table
        var stream = StreetMeshSkin(handle: Self.handle, binding: binding, framesInFlight: 3, budgetBytes: Self.ringLimit,
                                    deformation: volume ? .rigidDualQuaternion : .linear)
        stream.usesSurfaceGradients = true
        if surfaces { stream.fiberMaterial = .init(rawValue: RigStudy.Surface.wisps.rawValue) }
        if humanLight {
            guard study, lighting != nil, diffusion, imported == nil else { throw RenderError.resources }
            for material in binding.mesh.materials {
                stream.finishes[material.handle] = RigStudy.finish(for: material.handle.rawValue)
            }
        }
        if diffusion {
            // Authored study parameters, not measured tissue properties.
            guard study, let profile = SkinDiffuseProfile(material: .init(rawValue: RigStudy.Surface.face.rawValue),
                                                            radius: 0.08, lengths: portraitFit?.diffusion ?? [0.0036, 0.0016, 0.0009])
            else { throw RenderError.resources }
            stream.diffusion = profile
        }
        skin = stream.withResidencyBudget(skinLedger)
    }

    /// Reconstruct one preview frame without advancing the live session or
    /// publishing intermediate effects. Never jump over procedural updates.
    func seekFrame(to tick: Int) throws -> Frame? {
        guard (0...initial.end).contains(tick) else { return nil }
        var sample = initial
        for _ in 0..<tick { try sample.step() }
        return frame(sample)
    }

    func frame(_ motion: RigMotion) -> Frame? {
        let z = motion.travel
        guard let actor = BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: Self.handle,
                                                          actorID: .init(rawValue: 1)),
              let floor = BoxSceneSnapshot.Box(center: [0,-0.05,0], size: [20,0.1,20],
                                                linearColor: [0.24,0.27,0.30]),
              let wall = BoxSceneSnapshot.Box(center: [-2,2.5,0], size: [0.1,7,20],
                                               linearColor: [0.16,0.21,0.26]) else { return nil }
        guard let back = BoxSceneSnapshot.Box(center: [0,2.5,-3], size: [12,7,0.1],
                                               linearColor: [0.20,0.245,0.30]) else { return nil }
        var boxes = [wall, back]
        if let reaction = motion.reaction {
            guard let slider = BoxSceneSnapshot.Box(center: reaction.position(at: motion.sampleTime),
                size: SIMD3(repeating: 0.18), linearColor: [0.06,0.47,0.36]) else { return nil }
            boxes.append(slider)
        }
        var placements = [actor]
        if let neighbor, let observer = motion.neighbor {
            guard let placement = neighbor.placement(observer) else { return nil }
            placements.append(placement)
        }
        if motion.course == .ramp {
            guard let ramp = BoxSceneSnapshot.MeshPlacement(translation: .zero, resource: Self.rampHandle) else { return nil }
            placements.append(ramp)
        } else { boxes.insert(floor, at: 0) }
        if motion.curb {
            let h = RigMotion.rise
            guard let step = BoxSceneSnapshot.Box(center: [0, h/2, RigMotion.edge + 3], size: [8,h,6],
                                                   linearColor: [0.32,0.34,0.36]) else { return nil }
            boxes.append(step)
            if motion.course == .stairs {
                guard let upper = BoxSceneSnapshot.Box(center: [0,1.5*h,4.26], size: [8,h,6],
                                                       linearColor: [0.23,0.29,0.35]) else { return nil }
                boxes.append(upper)
            }
        }
        if motion.extended || (motion.curb && motion.sampleTime > 310) {
            let scale = motion.extended ? 1 : max(0.05, RigMotion.ease((motion.sampleTime - 310) / 20))
            let grip = motion.handTarget(.rightHand)
            func add(_ center: SIMD3<Float>, _ size: SIMD3<Float>, _ color: SIMD3<Float>) -> Bool {
                guard let object = BoxSceneSnapshot.Box(center: center, size: size * scale, linearColor: color)
                else { return false }
                boxes.append(object)
                return true
            }
            let metal = SIMD3<Float>(0.18,0.32,0.39)
            switch motion.course {
            case .legacy:
                guard add(grip, [0.055,0.11,0.055], [0.12,0.78,0.68]) else { return nil }
            case .level:
                if let cup = motion.cup {
                    guard cup.place(motion, boxes: &boxes, placements: &placements) else { return nil }
                    break
                }
                if let hand = motion.grip {
                    let center = hand.center(motion.sampleTime, ground: motion.ground(1.8))
                    guard let bar = BoxSceneSnapshot.Box(center: center, size: [0.03,0.29,0.03],
                        linearColor: metal, headingRadians: -hand.turn(motion.sampleTime)),
                          add([0.56,center.y-0.49,1.48], [0.04,0.74,0.04], metal),
                          add((center + SIMD3(0.56,center.y,1.48))*0.5 - [0,0.13,0], [0.08,0.03,0.055], metal)
                    else { return nil }
                    boxes.append(bar)
                    break
                }
                let h = grip.y - motion.ground(grip.z) + 0.2
                guard add(grip, [0.035,0.29,0.035], metal),
                      add([grip.x + 0.13, grip.y + 0.2 - h/2, grip.z], [0.045,h,0.12], metal)
                else { return nil }
                for dy: Float in [-0.13,0.13] {
                    guard add(grip + SIMD3(0.055,dy,0), [0.11,0.025,0.035], metal) else { return nil }
                }
            case .ramp:
                guard add(grip, [0.04,0.04,0.84], metal) else { return nil }
                for dz: Float in [-0.37,0.37] {
                    let h = grip.y - motion.ground(grip.z + dz)
                    guard add(grip + SIMD3(0,-h/2,dz), [0.035,h,0.035], metal) else { return nil }
                }
            case .stairs:
                let center = (grip + motion.handTarget(.leftHand)) / 2
                let h = center.y - motion.ground(center.z) - 0.13
                guard add(center, [0.21,0.20,0.44], [0.56,0.33,0.15]),
                      add(center - SIMD3(0,0.115,0), [0.25,0.03,0.48], metal),
                      add(center - SIMD3(0,0.13 + h/2,0), [0.05,h,0.05], metal) else { return nil }
            }
        }
        for i in -4...8 {
            guard let mark = BoxSceneSnapshot.Box(center: [-0.6,motion.ground(Float(i) * 0.36) + 0.001,Float(i) * 0.36], size: [0.24,0.002,0.02],
                                                   linearColor: [0.84,0.72,0.49]) else { return nil }
            boxes.append(mark)
        }
        var eye = Self.courseEye(fixed: fixed, travel: z, elevation: motion.elevation)
        var target: SIMD3<Float> = fixed ? [0,1,0.9] : [0,0.92 + motion.elevation,z]
        if fixed && motion.cup != nil {
            // Keep the fingers in view past the near side of the cup.
            eye = [1.85,1.55,3.9]
            target = [0.15,1.05,1.25]
        }
        if portrait {
            let hip = motion.rig.joints[RigMotion.Bone.hips.rawValue].restLocal.translation.y
            target = [0, hip + 0.75 + motion.elevation,z]
            eye = target + simd_quatf(angle: motion.heading, axis: RigMotion.y).act([0.018,0.024,0.49])
        }
        guard let view = BoxSceneSnapshot(eye: eye, target: target,
                                         boxes: boxes, meshPlacements: placements) else { return nil }
        return Frame(snapshot: view, pose: motion.renderPose)
    }

    private func stage(_ input: NativeStreetSceneInput) -> NativeStreetScene.StagedSkinnedUpdate? {
        if input.reset {
            guard let view = frame(initial) else { return nil }
            return .init(frame: view) { [self] in
                clock.reset()
                paused = false
                accepted = initial
                displayed = initial
            }
        }
        let nextPaused = input.action ? !paused : paused
        func hold() -> NativeStreetScene.StagedSkinnedUpdate? {
            guard nextPaused != paused, let view = frame(displayed) else { return nil }
            return .holding(frame: view) { [self] in paused = nextPaused }
        }
        guard !nextPaused, accepted.tick < accepted.end else { return hold() }
        var time = clock
        let update = time.advance(elapsedSeconds: input.elapsedSeconds * (slow ? 0.5 : 1))
        guard update.status == .advanced else { return hold() }
        var next = accepted
        do {
            for _ in 0..<update.fixedSteps { try next.step() }
            var render = next
            if update.interpolationAlpha > 0 { try render.step(fraction: update.interpolationAlpha) }
            guard let result = frame(render) else { return nil }
            let stagedTime = time, stagedMotion = next, stagedDisplay = render
            return .init(frame: result) { [self] in
                clock = stagedTime
                accepted = stagedMotion
                displayed = stagedDisplay
                paused = nextPaused
            }
        } catch { return nil }
    }

    /// One bounded take for both the short drawable probe and its offscreen
    /// control. The ordinary interactive lab continues to use live elapsed time.
    func replayScene() throws -> NativeStreetScene {
        let step = NativeStreetSceneInput(elapsedSeconds: RigMotion.delta)
        return try scene().replayingForWindowProbe(Array(repeating: step, count: initial.end * (slow ? 2 : 1)))
    }

    func scene() throws -> NativeStreetScene {
        guard let start = frame(initial),
              let scene = NativeStreetScene.stagingSkinned(meshTable: table, initialFrame: start, skin: skin,
                                                           update: { [self] _, input in stage(input) })
        else { throw RenderError.resources }
        return scene
    }
}
