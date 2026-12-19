import AegisCore
import AegisMetal

extension RigMotion {
    /// Fixture labels describe the intended support at each take. The lab
    /// controller still owns root movement and contact correction.
    static func verifyPoseSearch() throws {
        let source = try skeleton()
        let originals = try [Motion.idle, .walk, .turn, .stop].map { try clip($0, rig: source) }
        for longLegs in [false, true] {
            let rig = try skeleton(longLegs: longLegs)
            let clips = try originals.map { original in
                guard longLegs else { return original }
                guard let transferred = original.retargeted(to: rig, maximumJoints: 24, maximumKeyframes: 256)
                else { throw RenderError.resources }
                return transferred
            }
            let samples: [PoseSearch.Sample] = [
                .init(clip: 0, timeSeconds: 0, contact: .both),
                .init(clip: 1, timeSeconds: 0, contact: .left),
                .init(clip: 1, timeSeconds: 32 * delta, contact: .right),
                .init(clip: 2, timeSeconds: 0, contact: .both),
                .init(clip: 3, timeSeconds: 0, contact: .both)
            ]
            let joints = [Bone.hips, .leftAnkle, .rightAnkle, .leftHand, .rightHand].map(\.rawValue)
            var search = try PoseSearch(skeleton: rig, clips: clips, samples: samples,
                                        featureJoints: joints, horizonSeconds: 4 * delta)
            for contact in [PoseSearch.Contact.both, .left, .right, .both] {
                let before = search.player.pose.locals
                let match = try search.select(displacementXZ: .zero, contact: contact,
                                              trajectoryWeight: 0, fadeSeconds: 8 * delta)
                guard match.contact == contact, search.player.index == match.clip,
                      search.player.pose.locals == before else { throw RenderError.resources }
                for step in 0..<4 {
                    let beforeTime = search.player.timeSeconds
                    let distance = step == 0 ? 0.0 : delta
                    guard search.advance(seconds: delta, distanceMetres: distance, metresPerCycle: 1),
                          step == 0 ? search.player.timeSeconds == beforeTime : search.player.timeSeconds > beforeTime,
                          rig.skinningMatrices(for: search.player.pose) != nil
                    else { throw RenderError.resources }
                }
            }
            let prior = search.player.pose.locals
            do {
                _ = try search.select(displacementXZ: .zero, contact: .airborne,
                                      trajectoryWeight: 0, fadeSeconds: 0)
                throw RenderError.resources
            } catch PoseSearch.Failure.noCompatibleContact { }
            guard search.player.pose.locals == prior, search.advance(seconds: delta) else {
                throw RenderError.resources
            }
        }
    }
}
