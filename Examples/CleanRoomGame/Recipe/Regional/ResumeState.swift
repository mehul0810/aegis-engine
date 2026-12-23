import AegisAssets
import AegisCore
import Foundation

extension RegionalDrive {
    /// The resumed pages stay in memory. A game chooses whether and when to save them.
    @MainActor final class LiveWorld {
        private(set) var depot: WorldStatePage
        private(set) var district: WorldStatePage
        private(set) var tick: UInt64
        private(set) var delivered: Bool

        init(_ seed: ResumeSeed) throws {
            guard let depot = seed.group.pages[1], let district = seed.group.pages[2],
                  depot.tick == seed.tick, district.tick == seed.tick,
                  depot.deltas[1] == nil, district.deltas[1] != nil else { throw Failure.mismatch }
            self.depot = depot
            self.district = district
            tick = seed.tick
            delivered = seed.snapshot.goalReached
        }

        func step(_ scene: SceneSnapshot) throws {
            guard tick < UInt64.max else { throw Failure.route }
            let next = tick + 1
            var stagedDepot = depot, stagedDistrict = district
            guard try stagedDepot.advance(to: next, maximumEvents: 1, apply: { _, _ in throw Failure.route }),
                  try stagedDistrict.advance(to: next, maximumEvents: 1, apply: { event, _ in event.value })
            else { throw Failure.route }
            var finished = delivered
            if scene.goalReached && !finished {
                guard let task = stagedDistrict.actorStates[1]?.activity, task.target == 7, task.step == 1,
                      let recipient = stagedDistrict.deltas[7], stagedDistrict.pending.isEmpty,
                      stagedDistrict.deltas[1]?.value == 1,
                      stagedDistrict.deltas[1]?.cell == recipient.cell else { throw Failure.route }
                try stagedDistrict.finishActivity(task, relationship: 1)
                finished = true
            }
            depot = stagedDepot
            district = stagedDistrict
            tick = next
            delivered = finished
        }
    }

    @MainActor final class PlayState {
        let objective: Objective
        let motion: CourierMotion
        let start: SIMD2<Float>
        private(set) var world: LiveWorld?
        private(set) var failed = false

        init(border: Int, motion: CourierMotion, start: SIMD2<Float>, seed: ResumeSeed?) throws {
            objective = Objective(border)
            self.motion = motion
            self.start = start
            if let seed {
                world = try LiveWorld(seed)
                if let gait = seed.gait {
                    guard motion.restore(gait, scene: seed.snapshot) else { throw Failure.mismatch }
                } else { motion.step(seed.snapshot) }
                objective.restoreDistrict(delivered: seed.snapshot.goalReached)
                _ = objective.update(seed.snapshot)
            }
        }

        func step(_ scene: SceneSnapshot) {
            motion.step(scene)
            guard !failed, let world else { return }
            do { try world.step(scene) } catch { failed = true }
        }

        func update(_ scene: SceneSnapshot) -> String {
            failed ? "Route state error · R to restart" : objective.update(scene)
        }

        func reset() {
            world = nil
            failed = false
            motion.reset(start)
            objective.reset()
        }
    }

}
