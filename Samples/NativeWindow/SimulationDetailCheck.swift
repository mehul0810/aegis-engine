import AegisCore

extension InteractionSimulation {
    /// Same two authoritative entities under two grants. Only optional pose work may change.
    static func verifyDetail(healthy: OptionalWorkOrchestrator.Plan,
                             stressed: OptionalWorkOrchestrator.Plan) throws {
        guard let origin = WorldPosition(meters: [1e12, 0, 0]),
              let pose = SceneRenderPose(position: origin, orientation: .identity),
              let rest = Skeleton.Transform(), let lifted = Skeleton.Transform(translation: [0, 1, 0]),
              let rig = Skeleton(id: 1, joints: [.init(id: 1, parentIndex: nil, restLocal: rest)], maximumJoints: 1),
              let clip = SkeletalClip(skeleton: rig, durationSeconds: 1,
                  tracks: [.init(jointIndex: 0, keyframes: [.init(timeSeconds: 0, transform: rest),
                                                           .init(timeSeconds: 1, transform: lifted)])],
                  maximumKeyframes: 2) else { throw Failure.invalidFixture }
        let simulation = try EntitySimulation(capacity: 2, maximumCellsPerTick: 2,
            maximumCandidatesPerTick: 2, maximumMutationsPerTick: 2, maximumQueuedDestructions: 1)
        let primary = try simulation.create(.init(pose: pose, cell: 1, activation: .active))
        _ = try simulation.create(.init(pose: pose, cell: 1, activation: .active))
        for (plan, time, expected) in [(healthy, UInt64(1), [UInt64(2)]), (healthy, 2, []), (stressed, 4, [])] {
            try simulation.tick(seconds: 1.0 / 60, activeCells: [1, 2], origin: origin,
                                maximumAxisOffsetMeters: 8) { tick in
                let detail = try tick.selectDetail(plan: plan, now: time, maximumOptional: 1,
                                                   nearDistance: 4, distantInterval: 3) { actor in
                    let critical = actor.entity == primary
                    return .init(id: critical ? 1 : 2, critical: critical, visible: true,
                                 distance: 1, predictedDistance: 1, lastDetailTick: tick.index == 0 ? nil : 0)
                }
                guard detail.mandatory == [1], detail.optional == expected, tick.activeEntities.count == 2
                else { throw Failure.verificationFailed }
                for _ in detail.mandatory + detail.optional {
                    guard clip.sample(at: Double(tick.index + 1) * tick.seconds) != nil
                    else { throw Failure.verificationFailed }
                }
                return tick.activeEntities.map {
                    .set($0.entity, .init(pose: pose, cell: 2, activation: .active))
                }
            }
        }
        guard simulation.completedTicks == 3 else { throw Failure.verificationFailed }
    }
}
