import AegisAssets
import AegisCore
import AegisPlatform
import Darwin
import Foundation
import simd

extension RegionalDrive {
    /// An opt-in live slot is bound to a separately validated scripted handoff.
    /// This fixture saves only the driving state in the destination district.
    @MainActor final class LiveSave {
        private static let magic = Data("RGNLIV01".utf8)
        let seed: ResumeSeed
        private let jobs: EngineJobSystem
        private let writer: WorldStateGroup.Writer
        private var ticket: EngineJobHandle<Void>?
        private(set) var failed = false
        private var ended = false

        init(seed: ResumeSeed, slot: String) throws {
            guard !seed.snapshot.goalReached, seed.snapshot.driving, validSlot(slot),
                  mkdir(slot, 0o700) == 0 else { throw Failure.checkpoint }
            self.seed = seed
            let reservation = WorldStateGroup.Writer.minimumReservation
            guard let config = EngineJobSystemConfiguration(maximumConcurrentJobs: 1, maximumQueuedJobs: 1,
                                                               maximumOutstandingMemoryBytes: reservation)
            else { throw Failure.checkpoint }
            jobs = EngineJobSystem(configuration: config)
            let store = try CheckpointStore(directory: URL(fileURLWithPath: slot, isDirectory: true))
            writer = try WorldStateGroup.Writer(store: store, jobs: jobs, estimatedMemoryBytes: reservation)
        }

        enum SaveState { case waiting, saving, saved, failed, ended }
        var saveState: SaveState {
            if failed { return .failed }
            if let ticket {
                guard let outcome = ticket.outcome else { return .saving }
                switch outcome { case .success: return .saved; case .failure: return .failed }
            }
            return ended ? .ended : .waiting
        }

        func status(scene: SceneSnapshot, world: LiveWorld?, routeFailed: Bool) -> String {
            if ticket == nil && (routeFailed || world == nil || scene.goalReached ||
                (world.map { $0.tick > seed.tick && $0.tick - seed.tick > 3600 } ?? false)) { ended = true }
            switch saveState {
            case .waiting: return "Steer within district to save"
            case .saving: return "Saving · wait before quitting"
            case .saved: return ended ? "Earlier checkpoint saved · use a new slot for another" : "Checkpoint saved · later progress is not saved"
            case .failed: return "Save failed · relaunch with a new slot"
            case .ended: return "No checkpoint saved · relaunch with a new slot"
            }
        }

        var finished: Bool { if case .saved = saveState { return true }; return false }
        var hasFailed: Bool { if case .failed = saveState { return true }; return false }
        func reject() { failed = true }
        func reset() { ended = true }

        func requested(_ scene: SceneSnapshot, world: LiveWorld?, failed: Bool) -> Bool {
            guard ticket == nil, !self.failed, !ended, !failed, let world, world.tick > seed.tick,
                  world.tick - seed.tick <= 3600 else { return false }
            return scene.driving && !scene.goalReached && scene.car.position.y <= Float(seed.border)
                && abs(scene.car.heading) >= 0.02 && scene.speed > 0
        }

        func submit(data: Data, tick: UInt64, snapshot: SceneSnapshot, world: LiveWorld) -> EngineJobHandle<Void>? {
            guard ticket == nil, !failed, tick == world.tick, snapshot.driving, !snapshot.goalReached else {
                failed = true; return nil
            }
            do {
                let bytes = Self.magic + seed.checkpoint + data
                let group = try WorldStateGroup([world.depot, world.district], simulation: bytes)
                let frozen = seed
                ticket = try writer.submit(group, replacing: nil, validatingSimulation: { bytes, group in
                    _ = try Self.validate(bytes, group: group, source: frozen)
                })
                return ticket
            } catch { failed = true; return nil }
        }

        nonisolated static func validate(_ bytes: Data, group: WorldStateGroup, source: ResumeSeed) throws -> StreetSimulation {
            guard bytes.count == 184, bytes.prefix(8) == Data("RGNLIV01".utf8),
                  Data(bytes.dropFirst(8).prefix(88)) == source.checkpoint,
                  !source.snapshot.goalReached, source.snapshot.driving,
                  var depot = source.group.pages[1], var district = source.group.pages[2],
                  let target = group.pages[1]?.tick, target > source.tick, target - source.tick <= 3600,
                  group.pages[2]?.tick == target else { throw Failure.mismatch }
            let current = Data(bytes.suffix(88))
            var sim = StreetSimulation(layout: source.layout)
            do { try sim.restoreCheckpoint(current, contentID: source.contentID, tick: target) }
            catch { throw Failure.mismatch }
            let scene = sim.snapshot
            guard scene.driving, !scene.goalReached, scene.car.position.y <= Float(source.border),
                  simd_distance(scene.car.position, source.layout.goal) >= 3,
                  abs(scene.car.heading) >= 0.02, scene.speed > 0, current[86] == 0,
                  try depot.advance(to: target, maximumEvents: 1, apply: { _, _ in throw Failure.mismatch }),
                  try district.advance(to: target, maximumEvents: 1, apply: { event, _ in event.value }),
                  try WorldStateGroup([depot, district], simulation: bytes) == group else { throw Failure.mismatch }
            return sim
        }

        nonisolated static func load(source: ResumeSeed, slot: String) throws -> ResumeSeed {
            guard validSlot(slot) else { throw Failure.usage }
            let store = try CheckpointStore(directory: URL(fileURLWithPath: slot, isDirectory: true))
            guard let group = try WorldStateGroup.loadSimulation(from: store, validatingSimulation: { bytes, group in
                _ = try validate(bytes, group: group, source: source)
            }), let bytes = group.simulation, let tick = group.pages[1]?.tick else { throw Failure.checkpoint }
            let sim = try validate(bytes, group: group, source: source)
            return ResumeSeed(layout: source.layout, border: source.border, checkpoint: Data(bytes.suffix(88)),
                              contentID: source.contentID, tick: tick, snapshot: sim.snapshot, group: group, fallback: false)
        }
    }

    @MainActor static func play(resuming name: String? = nil, saving slot: String? = nil,
                                liveSource: String? = nil, liveSlot: String? = nil) throws {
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
        var presentation = try feedback(table: table, skin: skin, state: state, seed: seed)
        let save: LiveSave?
        if let slot, let seed {
            let live = try LiveSave(seed: seed, slot: slot)
            save = live
            guard let capture = NativeStreetCheckpointCapture.publishing(contentID: seed.contentID,
                requested: { live.requested($0, world: state.world, failed: state.failed) },
                publish: { result in
                    guard case let .success(value) = result, let world = state.world else { live.reject(); return nil }
                    return live.submit(data: value.data, tick: value.tick, snapshot: value.snapshot, world: world)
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
        _ = try feedback(table: table, skin: skin, state: state, seed: restored)
        guard state.objective.stage == .handoff, let world = state.world,
              world.tick == restored.tick, world.district.pending.isEmpty,
              world.district.actorStates[1]?.activity?.step == 1 else { throw Failure.mismatch }
        var simulation = StreetSimulation(layout: restored.layout)
        try simulation.restoreCheckpoint(restored.checkpoint, contentID: restored.contentID, tick: restored.tick)
        simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(), onStep: state.step)
        guard !state.failed, world.tick == restored.tick + 1, world.district.pending.isEmpty else { throw Failure.mismatch }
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
                                heading: restored.snapshot.car.heading)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    /// A separate-process diagnostic of the exact game-owned writer and validator.
    /// The native host's capture callback has separate lifecycle tests.
    @MainActor static func checkLiveSave(source: String, slot: String, steering: Bool = true, late: Bool = false) throws {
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
        for _ in 0..<12 {
            simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1, steer: steering ? 1 : 0)) {
                do { try world.step($0) } catch { save.reject() }
            }
            simulation.advance(elapsed: 0, controls: Controls())
            if save.requested(simulation.snapshot, world: world, failed: false) { break }
        }
        guard save.requested(simulation.snapshot, world: world, failed: false) else { throw Failure.route }
        let data = try simulation.checkpoint(contentID: seed.contentID, tick: world.tick)
        guard let ticket = save.submit(data: data, tick: world.tick, snapshot: simulation.snapshot, world: world)
        else { throw Failure.checkpoint }
        let deadline = Date().addingTimeInterval(3)
        while !save.finished && !save.hasFailed && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        guard save.finished, case .success? = ticket.outcome else { throw Failure.checkpoint }
        try inspectLive(source: source, slot: slot)
    }
}
