import AegisCore
import AegisPlatform
import Foundation
import simd

extension RegionalDrive {
    /// Exercise the same game-owned gait and publication path without opening a window.
    @MainActor static func checkFootSave(source: String, slot: String) throws {
        guard validSlot(source), validSlot(slot), source != slot else { throw Failure.usage }
        let seed = try resumeSeed(source)
        let (_, skin) = try actorSetup(slots: NativeStreetPresentation.skinFrameCount)
        let motion = try CourierMotion(skin.binding.skeleton, start: seed.layout.playerStart)
        let state = try PlayState(border: seed.border, motion: motion, start: seed.layout.playerStart, seed: seed)
        let save = try LiveSave(seed: seed, slot: slot, onFoot: true)
        var simulation = StreetSimulation(layout: seed.layout)
        try simulation.restoreCheckpoint(seed.checkpoint, contentID: seed.contentID, tick: seed.tick)
        let step = StreetSimulation.fixedStep
        func advance(_ elapsed: Double, _ controls: Controls) {
            simulation.advance(elapsed: elapsed, controls: controls, onStep: state.step)
            simulation.advance(elapsed: 0, controls: Controls())
            _ = state.update(simulation.snapshot)
        }
        for _ in 0..<90 {
            if simulation.snapshot.speed == 0 { break }
            advance(step, Controls())
        }
        guard simulation.snapshot.speed == 0, !simulation.snapshot.goalReached else { throw Failure.route }
        advance(step, Controls(interact: true))
        guard !simulation.snapshot.driving else { throw Failure.route }
        for _ in 0..<5 { advance(step, Controls(throttle: 1)) }
        advance(step / 2, Controls())
        guard let world = state.world, !state.failed, let gait = motion.checkpoint(simulation.snapshot),
              gait.eighths == 5, motion.pose.locals != skin.binding.skeleton.restPose.locals else { throw Failure.route }
        func publish() throws {
            guard let gait = motion.checkpoint(simulation.snapshot),
                  save.requested(simulation.snapshot, world: world, failed: state.failed, gait: gait) else { throw Failure.route }
            let bytes = try simulation.checkpoint(contentID: seed.contentID, tick: world.tick)
            guard let ticket = save.submit(data: bytes, tick: world.tick, snapshot: simulation.snapshot,
                                           world: world, gait: gait) else { throw Failure.checkpoint }
            let deadline = Date().addingTimeInterval(3)
            while ticket.outcome == nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            guard case .success? = ticket.outcome else { throw Failure.checkpoint }
            _ = save.savedCount
        }
        try publish()
        let first = try LiveSave.load(source: seed, slot: slot)
        let restoredMotion = try CourierMotion(skin.binding.skeleton, start: seed.layout.playerStart)
        let restored = try PlayState(border: seed.border, motion: restoredMotion, start: seed.layout.playerStart, seed: first)
        guard restored.objective.stage == .handoff, restoredMotion.pose.locals == motion.pose.locals,
              first.snapshot == simulation.snapshot, let otherWorld = restored.world else { throw Failure.mismatch }
        var replay = StreetSimulation(layout: seed.layout)
        try replay.restoreCheckpoint(first.checkpoint, contentID: seed.contentID, tick: first.tick)
        let frames: [(Double, Controls)] = [(step / 2, Controls(throttle: 1)),
            (step * 2, Controls(throttle: 1, steer: 1)), (step, Controls(throttle: -1))]
            + Array(repeating: (step, Controls()), count: 8) + [(step, Controls(throttle: 1))]
        for (index, frame) in frames.enumerated() {
            let (elapsed, input) = frame
            advance(elapsed, input)
            replay.advance(elapsed: elapsed, controls: input, onStep: restored.step)
            replay.advance(elapsed: 0, controls: Controls())
            _ = restored.update(replay.snapshot)
            guard !state.failed, !restored.failed, !motion.failed, !restoredMotion.failed,
                  simulation.snapshot == replay.snapshot, motion.pose.locals == restoredMotion.pose.locals,
                  world.tick == otherWorld.tick, world.depot == otherWorld.depot,
                  world.district == otherWorld.district,
                  try simulation.checkpoint(contentID: seed.contentID, tick: world.tick)
                    == replay.checkpoint(contentID: seed.contentID, tick: otherWorld.tick),
                  index != 0 || world.tick == first.tick + 1,
                  index != 1 || world.tick == first.tick + 3 else { throw Failure.mismatch }
        }
        guard simd_distance(simulation.snapshot.player.position, simulation.snapshot.car.position) < 2.7 else { throw Failure.route }
        advance(0, Controls(interact: true)) // Preserve a queued edge with no elapsed tick.
        try publish()
        guard save.savedCount == 2 else { throw Failure.checkpoint }
        let second = try LiveSave.load(source: seed, slot: slot)
        let secondMotion = try CourierMotion(skin.binding.skeleton, start: seed.layout.playerStart)
        let secondState = try PlayState(border: seed.border, motion: secondMotion, start: seed.layout.playerStart, seed: second)
        guard secondState.objective.stage == .handoff, second.snapshot == simulation.snapshot,
              secondMotion.pose.locals == motion.pose.locals else { throw Failure.mismatch }
        var pending = StreetSimulation(layout: seed.layout)
        try pending.restoreCheckpoint(second.checkpoint, contentID: seed.contentID, tick: second.tick)
        pending.advance(elapsed: step, controls: Controls())
        guard pending.snapshot.driving else { throw Failure.mismatch }
        pending.advance(elapsed: step, controls: Controls())
        guard pending.snapshot.driving else { throw Failure.mismatch }
        try inspectLive(source: source, slot: slot)
    }
}
