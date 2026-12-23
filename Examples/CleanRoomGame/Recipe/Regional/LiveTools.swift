import AegisAssets
import AegisCore
import AegisPlatform
import Darwin
import Foundation
import simd

extension RegionalDrive {
    @MainActor static func play(resuming name: String? = nil, saving slot: String? = nil,
                                liveSource: String? = nil, liveSlot: String? = nil, onFoot: Bool = false) throws {
        if let slot {
            guard let name, validSlot(name), validSlot(slot), name != slot else { throw Failure.usage }
        }
        let seed: ResumeSeed?
        if let liveSource, let liveSlot {
            guard validSlot(liveSource), validSlot(liveSlot), liveSource != liveSlot else { throw Failure.usage }
            seed = try LiveSave.load(source: resumeSeed(liveSource), slot: liveSlot)
        } else { seed = try name.map(resumeSeed) }
        let route: (StreetLayout, Int)
        if let seed { route = (seed.layout, seed.border) } else { route = try loadRoute() }
        let (layout, border) = route
        let (table, skin) = try actorSetup(slots: NativeStreetPresentation.skinFrameCount)
        let motion = try CourierMotion(skin.binding.skeleton, start: layout.playerStart)
        let state = try PlayState(border: border, motion: motion, start: layout.playerStart, seed: seed)
        if seed?.gait != nil, skin.binding.palette(for: motion.pose) == nil { throw Failure.mismatch }
        var presentation = try feedback(table: table, skin: skin, state: state, seed: seed)
        let save: LiveSave?
        if let slot, let seed {
            let live = try LiveSave(seed: seed, slot: slot, onFoot: onFoot)
            save = live
            guard let capture = NativeStreetCheckpointCapture.publishing(contentID: seed.contentID,
                requested: { scene in live.requested(scene, world: state.world, failed: state.failed,
                                                      gait: onFoot ? state.motion.checkpoint(scene) : nil) },
                publish: { result in
                    guard case let .success(value) = result, let world = state.world else { live.reject(); return nil }
                    return live.submit(data: value.data, tick: value.tick, snapshot: value.snapshot, world: world,
                                       gait: onFoot ? state.motion.checkpoint(value.snapshot) : nil)
                }) else { throw Failure.checkpoint }
            presentation = NativeStreetPresentation(actorMeshes: table, pedestrianSkin: skin, onStep: state.step,
                pose: { _ in state.motion.pose }, update: { scene in
                    "\(state.update(scene)) · \(live.status(scene: scene, world: state.world, routeFailed: state.failed))"
                }, reset: { state.reset(); live.reset() })
                .withInitialCheckpoint(try initialCheckpoint(seed)).withCheckpointCapture(capture)
        } else { save = nil }
        guard NativeStreetApp.runReportingStartupFailure(layout: layout, title: "Courier · Esc to close",
                                                         presentation: presentation,
                                                         decoration: try streetscape(border: border),
                                                         directionalShadow: try shadows()) == nil
        else { throw Failure.nativeStartup }
        guard !state.failed else { throw Failure.route }
        if let save, !save.finished { throw Failure.checkpoint }
    }

    @MainActor private static func initialCheckpoint(_ seed: ResumeSeed) throws -> NativeStreetInitialCheckpoint {
        guard let value = NativeStreetInitialCheckpoint(data: seed.checkpoint, contentID: seed.contentID, tick: seed.tick)
        else { throw Failure.mismatch }
        return value
    }

    struct LiveReport: Encodable {
        let status = "verified"
        let scope = "headless-state-only"
        let sourceTick: UInt64
        let tick: UInt64
        let vehicleX: Float
        let vehicleZ: Float
        let heading: Float
        let gaitPhase: Float?
        let gaitEighths: UInt8?
        let owner = 2
        let deliveries = 0
    }

    @MainActor static func inspectLive(source: String, slot: String) throws {
        guard validSlot(source), validSlot(slot), source != slot else { throw Failure.usage }
        let original = try resumeSeed(source)
        let restored = try LiveSave.load(source: original, slot: slot)
        let (table, skin) = try actorSetup(slots: NativeStreetPresentation.skinFrameCount)
        let motion = try CourierMotion(skin.binding.skeleton, start: restored.layout.playerStart)
        let state = try PlayState(border: restored.border, motion: motion, start: restored.layout.playerStart, seed: restored)
        if restored.gait != nil, skin.binding.palette(for: motion.pose) == nil { throw Failure.mismatch }
        _ = try feedback(table: table, skin: skin, state: state, seed: restored)
        guard state.objective.stage == .handoff, let world = state.world,
              world.tick == restored.tick, world.district.pending.isEmpty,
              world.district.actorStates[1]?.activity?.step == 1 else { throw Failure.mismatch }
        var simulation = StreetSimulation(layout: restored.layout)
        try simulation.restoreCheckpoint(restored.checkpoint, contentID: restored.contentID, tick: restored.tick)
        simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(), onStep: state.step)
        guard !state.failed, !motion.failed, world.tick == restored.tick + 1, world.district.pending.isEmpty else { throw Failure.mismatch }
        if simulation.snapshot.goalReached {
            guard world.delivered, world.district.actorStates[1]?.activity == nil,
                  world.district.actorStates[1]?.relationships[7] == 1 else { throw Failure.mismatch }
        } else {
            guard !world.delivered, world.district.actorStates[1]?.activity?.step == 1,
                  world.district.actorStates[1]?.relationships[7] == nil else { throw Failure.mismatch }
        }
        state.reset()
        guard state.world == nil, state.objective.stage == .approach else { throw Failure.mismatch }
        let report = LiveReport(sourceTick: original.tick, tick: restored.tick,
                                vehicleX: restored.snapshot.car.position.x,
                                vehicleZ: restored.snapshot.car.position.y,
                                heading: restored.snapshot.car.heading, gaitPhase: restored.gait?.phase,
                                gaitEighths: restored.gait?.eighths)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    /// A separate-process diagnostic of the exact game-owned writer and validator.
    /// The native host's capture callback has separate lifecycle tests.
    @MainActor static func checkLiveSave(source: String, slot: String, steering: Bool = true, late: Bool = false,
                                         single: Bool = false, failSecond: Bool = false) throws {
        guard validSlot(source), validSlot(slot), source != slot else { throw Failure.usage }
        let seed = try resumeSeed(source)
        let world = try LiveWorld(seed)
        let save = try LiveSave(seed: seed, slot: slot)
        var simulation = StreetSimulation(layout: seed.layout)
        try simulation.restoreCheckpoint(seed.checkpoint, contentID: seed.contentID, tick: seed.tick)
        if late {
            for _ in 0..<417 {
                if simd_distance(simulation.snapshot.car.position, seed.layout.goal) < 3.4 { break }
                simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1)) {
                    do { try world.step($0) } catch { save.reject() }
                }
                simulation.advance(elapsed: 0, controls: Controls())
            }
            guard !simulation.snapshot.goalReached,
                  simd_distance(simulation.snapshot.car.position, seed.layout.goal) < 3.4 else { throw Failure.route }
        }
        let target = (late || single) ? 1 : 2
        for _ in 0..<(steering ? 120 : 12) {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1, steer: steering ? 1 : 0)) {
                do { try world.step($0) } catch { save.reject() }
            }
            simulation.advance(elapsed: 0, controls: Controls())
            if simulation.snapshot.goalReached && save.savedCount == 1 && !failSecond { break }
            guard save.requested(simulation.snapshot, world: world, failed: false) else { continue }
            let priorCount = save.savedCount
            if failSecond && priorCount == 1 {
                guard mkdir("\(slot)/checkpoint.pending", 0o700) == 0 else { throw Failure.checkpoint }
            }
            let data = try simulation.checkpoint(contentID: seed.contentID, tick: world.tick)
            guard let ticket = save.submit(data: data, tick: world.tick, snapshot: simulation.snapshot, world: world)
            else { throw Failure.checkpoint }
            let deadline = Date().addingTimeInterval(3)
            while ticket.outcome == nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
            if failSecond && priorCount == 1 {
                guard case .failure? = ticket.outcome, save.hasFailed, save.savedCount == 1 else { throw Failure.checkpoint }
                try inspectLive(source: source, slot: slot)
                return
            }
            guard case .success? = ticket.outcome, save.savedCount == priorCount + 1 else { throw Failure.checkpoint }
            if save.savedCount == target { break }
        }
        let completedWithOne = target == 2 && save.savedCount == 1 && simulation.snapshot.goalReached && !failSecond
        guard save.finished, save.savedCount == target || completedWithOne else { throw Failure.route }
        try inspectLive(source: source, slot: slot)
    }
}
