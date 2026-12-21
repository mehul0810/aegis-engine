import AegisCore
import AegisMetal
import simd

/// A kinematic pickup on the level course. Only accepted ticks change
/// ownership. Render-only samples derive placement from the displayed palm.
struct RigCup {
    typealias V = SIMD3<Float>
    enum Interruption { case cancelled, displaced, unloaded }
    static let actor = BoxSceneSnapshot.ActorID(rawValue: 41)
    static let handle = BoxSceneSnapshot.ActorID(rawValue: 42)
    static let fine = SceneMeshResourceTable.Handle(rawValue: 10)
    static let coarse = SceneMeshResourceTable.Handle(rawValue: 11)
    static let offset = V(0.136,0,0)
    static let barSize = V(0.03,0.132,0.03)
    static let tint = V(0.08,0.36,0.43)
    static let handleTint = V(0.032,0.155,0.195)
    let rest: V
    private var events: SkeletalEventCursor
    private(set) var attached = false
    private(set) var markers = [UInt64]()
    private(set) var displaced = false
    private(set) var interruption: Interruption?
    private(set) var release: (start: Int, pose: Skeleton.Pose)?

    init(ground: Float) throws {
        rest = [0.5,1.26 + ground,1.48]
        guard let timeline = SkeletalEventCursor(markers: [.init(tick: 382,id: 1), .init(tick: 403,id: 2)],
            duration: 576, looping: false, maximumDeliveries: 2) else { throw RenderError.resources }
        events = timeline
    }

    func target(_ t: Float) -> V {
        if displaced { return rest + [0,3,0] }
        let lift = RigMotion.ease((t-382)/9) * RigMotion.ease((403-t)/9)
        return rest + [0,0.09*lift,0]
    }

    mutating func accept(_ tick: Int) throws {
        guard interruption == nil else { return }
        guard let updates = events.advance(through: UInt64(tick)) else { throw RenderError.resources }
        for event in updates {
            attached = event.id == 1
            markers.append(event.tick)
        }
    }

    mutating func displace() { displaced = true }

    mutating func interrupt(_ reason: Interruption, at tick: Int, pose: Skeleton.Pose) {
        guard interruption == nil else { return }
        attached = false
        interruption = reason
        release = (tick, pose)
    }

    func center(_ motion: RigMotion) -> V? {
        if interruption == .unloaded { return nil }
        if interruption == .displaced { return target(motion.sampleTime) }
        guard attached else { return rest }
        guard let grip = motion.grip, let matrices = motion.rig.globalMatrices(for: motion.pose) else { return nil }
        let wrist = matrices[RigMotion.Bone.rightHand.rawValue]
        let bar = wrist * SIMD4(grip.palm - V(RigGrip.half,0,0),1)
        return [bar.x,bar.y,bar.z]
    }

    func place(_ motion: RigMotion, boxes: inout [BoxSceneSnapshot.Box],
               placements: inout [BoxSceneSnapshot.MeshPlacement]) -> Bool {
        let top = rest + Self.offset - V(0,0.08,0)
        guard let stand = BoxSceneSnapshot.Box(center: [top.x,top.y/2,top.z],
                size: [0.116,top.y,0.116], linearColor: [0.24,0.135,0.06]) else { return false }
        boxes.append(stand)
        if interruption == .unloaded { return true }
        let resource = (389..<398).contains(motion.tick) ? Self.coarse : Self.fine
        guard let point = center(motion),
              let shell = BoxSceneSnapshot.MeshPlacement(translation: point + Self.offset, resource: resource, actorID: Self.actor),
              let handle = BoxSceneSnapshot.Box(center: point, size: Self.barSize, linearColor: Self.handleTint, actorID: Self.handle)
        else { return false }
        boxes.append(handle)
        placements.append(shell)
        for sign: Float in [-1,1] {
            guard let connector = BoxSceneSnapshot.Box(center: point + V(0.052,0.059*sign,0),
                size: [0.105,0.014,0.026], linearColor: Self.handleTint) else { return false }
            boxes.append(connector)
        }
        return true
    }

    // Turn a closed ceramic wall profile, including the inner rim and foot.
    static func mesh(sides: Int) throws -> SceneMesh {
        guard sides == 16 || sides == 48 else { throw RenderError.resources }
        let rings: [(Float,Float)] = [
            (0.014,-0.080),(0.032,-0.080),(0.038,-0.077),(0.040,-0.068),
            (0.046,0.066),(0.046,0.073),(0.045,0.075),(0.042,0.075),
            (0.041,0.073),(0.041,0.066),(0.035,-0.065),(0.031,-0.070),(0.014,-0.070)
        ]
        var vertices = [SceneMesh.Vertex]()
        var indices = [UInt16]()
        for (row, section) in rings.enumerated() {
            let a = rings[max(0,row-1)], b = rings[min(rings.count-1,row+1)]
            for i in 0..<sides {
                let angle = Float(i)*2*Float.pi/Float(sides)
                let radial = V(cos(angle),0,-sin(angle))
                let n = radial*(b.1-a.1) - V(0,b.0-a.0,0)
                vertices.append(.init(position: radial*section.0 + V(0,section.1,0), normal: n/simd_length(n)))
                if row > 0 {
                    let p = UInt16((row-1)*sides+i), q = UInt16((row-1)*sides+(i+1)%sides)
                    let w = UInt16(sides)
                    indices += [p,q,q+w,p,q+w,p+w]
                }
            }
        }
        for row in [0,rings.count-1] {
            let first = UInt16(row*sides)
            let center = UInt16(vertices.count)
            vertices.append(.init(position: [0,rings[row].1,0], normal: [0,row == 0 ? -1 : 1,0]))
            for i in 0..<sides {
                let p = first + UInt16(i)
                let q = first + UInt16((i+1)%sides)
                indices += row == 0 ? [center,q,p] : [center,p,q]
            }
        }
        guard let glaze = SceneMesh.MetallicRoughness(metallic: 0, roughness: 0.24),
              let mesh = SceneMesh(vertices: vertices, indices: indices, linearColor: tint,
                                   metallicRoughness: glaze, clearcoatFactor: 0.6, clearcoatRoughnessFactor: 0.17)
        else { throw RenderError.badCommand("Invalid cup surface") }
        return mesh
    }
}

struct RigCupCheck: Encodable {
    var maximumLift: Float = 0
    var maximumSlip: Float = 0
    var maximumStep: Float = 0
    var detailChanges = 0
    var attachedTicks = 0
    var seated = false
    var recoveryCases = 0
    var recoveryRotation: Float = 0
    var recoveryStep: Float = 0
    var visiblePixels = 0

    var passed: Bool {
        (0.089...0.091).contains(maximumLift) && maximumSlip <= 0.001 && maximumStep <= 0.02 &&
        detailChanges == 2 && attachedTicks == 21 && seated && recoveryCases == 3 &&
        recoveryRotation <= 0.3 && recoveryStep <= 0.09 && visiblePixels >= 50
    }

    mutating func measure(_ motion: RigMotion, _ scene: BoxSceneSnapshot,
                          previous: RigMotion) throws {
        guard let cup = motion.cup, let prior = previous.cup?.center(previous),
              let shell = scene.meshPlacements?.first(where: { $0.actorID == RigCup.actor }),
              let bar = scene.boxes.first(where: { $0.actorID == RigCup.handle }),
              shell.resource == ((389..<398).contains(motion.tick) ? RigCup.coarse : RigCup.fine),
              cup.attached == (382..<403).contains(motion.tick)
        else { throw RenderError.badCommand("Cup identity or event mismatch") }
        let point = shell.translation - RigCup.offset
        maximumStep = max(maximumStep,simd_distance(point,prior))
        maximumSlip = max(maximumSlip,simd_distance(point,bar.center),simd_distance(point,cup.target(motion.sampleTime)))
        maximumLift = max(maximumLift,point.y-cup.rest.y)
        if motion.sampleTime == Float(motion.tick) {
            if cup.attached { attachedTicks += 1 }
            if motion.tick == 389 || motion.tick == 398 { detailChanges += 1 }
        }
        if motion.tick == motion.end {
            seated = cup.markers == [382,403] && simd_distance(point,cup.rest) <= 0.001 && !cup.attached
        }
    }

    /// Exercise real pose and snapshot construction on forks of the accepted
    /// timeline. A discarded fork must not publish its ownership or events.
    @MainActor mutating func interrupt(_ original: RigMotion, reason: RigCup.Interruption,
                                       lab: RigPlayback) throws -> RigPlayback.Frame {
        var fork = original
        let markers = original.cup?.markers
        fork.interruptCup(reason)
        if reason == .displaced {
            guard fork.cup?.attached == true, fork.cup?.release == nil else { throw RenderError.resources }
            let targets = try fork.handContacts()
            guard fork.body.fitting(fork.pose, contacts: targets, positionToleranceMetres: 0.003,
                                    angleToleranceRadians: 0.001) == nil else { throw RenderError.resources }
        }
        for _ in 0..<48 {
            let before = fork.pose
            try fork.step()
            guard let frame = lab.frame(fork), let cup = fork.cup, cup.interruption == reason, !cup.attached, cup.markers == markers,
                  let a = fork.rig.globalMatrices(for: before), let b = fork.rig.globalMatrices(for: fork.pose)
            else { throw RenderError.badCommand("Stale cup attachment") }
            let shell = frame.snapshot.meshPlacements?.first { $0.actorID == RigCup.actor }
            let bar = frame.snapshot.boxes.first { $0.actorID == RigCup.handle }
            if reason == .unloaded {
                guard shell == nil, bar == nil else { throw RenderError.resources }
            } else {
                let expected = reason == .displaced ? cup.rest + [0,3,0] : cup.rest
                guard shell?.translation == expected + RigCup.offset, bar?.center == expected
                else { throw RenderError.resources }
            }
            for i in a.indices {
                let dot = simd_dot(before.locals[i].rotationXYZW, fork.pose.locals[i].rotationXYZW)
                recoveryRotation = max(recoveryRotation, 2*acos(min(1,abs(dot))))
                recoveryStep = max(recoveryStep,simd_distance(a[i].columns.3,b[i].columns.3))
            }
            if fork.tick >= original.tick + 24 {
                let start = RigMotion.Bone.rightShoulder.rawValue
                guard fork.pose.locals[start...] == fork.uncorrected.locals[start...] else {
                    throw RenderError.badCommand("Arm did not return to animation")
                }
            }
        }
        guard let frame = lab.frame(fork) else { throw RenderError.resources }
        recoveryCases += 1
        return frame
    }
}
