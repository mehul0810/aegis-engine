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
            var acceptedTicks: UInt64 = 0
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
                    acceptedTicks += 1
                }
                if contact == .left {
                    let keys = clips.reduce(0) { $0 + $1.keyframeCount }
                    guard let playback = SkeletalPlaybackCheckpointBudget(maximumBytes: 64 * 1024,
                        maximumJoints: rig.joints.count, maximumClips: clips.count, maximumKeyframes: keys,
                        maximumIdentityJointVisits: rig.joints.count * (clips.count + 1)),
                          let budget = PoseSearchCheckpointBudget(maximumBytes: 64 * 1024,
                            maximumCandidates: samples.count, maximumFeatureVectors: samples.count * joints.count,
                            playback: playback) else { throw RenderError.resources }
                    let record = try search.checkpoint(contentID: 0x504f5345, tick: acceptedTicks, budget: budget)
                    var restored = try PoseSearch(skeleton: rig, clips: clips, samples: Array(samples.reversed()),
                                                  featureJoints: joints, horizonSeconds: 4 * delta)
                    try restored.restoreCheckpoint(record, contentID: 0x504f5345, tick: acceptedTicks, budget: budget)
                    var expected = search
                    guard restored.player.pose.locals == expected.player.pose.locals,
                          restored.player.index == expected.player.index,
                          restored.player.timeSeconds == expected.player.timeSeconds,
                          restored.player.isTransitioning,
                          expected.advance(seconds: delta, distanceMetres: 0, metresPerCycle: 1),
                          restored.advance(seconds: delta, distanceMetres: 0, metresPerCycle: 1),
                          expected.player.pose.locals == restored.player.pose.locals else { throw RenderError.resources }
                    for next in [PoseSearch.Contact.right, .both] {
                        let a = try expected.select(displacementXZ: .zero, contact: next, trajectoryWeight: 0,
                                                    fadeSeconds: 8 * delta)
                        let b = try restored.select(displacementXZ: .zero, contact: next, trajectoryWeight: 0,
                                                    fadeSeconds: 8 * delta)
                        guard a == b else { throw RenderError.resources }
                        for distance in [0.0, delta] {
                            guard expected.advance(seconds: delta, distanceMetres: distance, metresPerCycle: 1),
                                  restored.advance(seconds: delta, distanceMetres: distance, metresPerCycle: 1),
                                  expected.player.pose.locals == restored.player.pose.locals,
                                  let x = rig.skinningMatrices(for: expected.player.pose),
                                  let y = rig.skinningMatrices(for: restored.player.pose),
                                  zip(x, y).allSatisfy({ pair in pair.0.columns.0 == pair.1.columns.0
                                      && pair.0.columns.1 == pair.1.columns.1 && pair.0.columns.2 == pair.1.columns.2
                                      && pair.0.columns.3 == pair.1.columns.3 }) else { throw RenderError.resources }
                        }
                    }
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
