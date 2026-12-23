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
        private var pending: WorldStateGroup?
        private var committed: WorldStateGroup?
        private var count = 0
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
        private func settle() {
            guard let ticket, let outcome = ticket.outcome else { return }
            self.ticket = nil
            switch outcome {
            case .success:
                if let pending { committed = pending; count += 1 } else { failed = true }
            case .failure: failed = true
            }
            pending = nil
        }

        var saveState: SaveState {
            settle()
            if failed { return .failed }
            if ticket != nil { return .saving }
            if committed != nil { return .saved }
            return ended ? .ended : .waiting
        }

        func status(scene: SceneSnapshot, world: LiveWorld?, routeFailed: Bool) -> String {
            settle()
            if ticket == nil && (routeFailed || world == nil || scene.goalReached ||
                (world.map { $0.tick > seed.tick && $0.tick - seed.tick > 3600 } ?? false)) { ended = true }
            switch saveState {
            case .waiting: return "Steer within district to save"
            case .saving: return "Saving · wait before quitting"
            case .saved:
                if count == 1 && !ended { return "Checkpoint 1 saved · continue driving for a second" }
                return "\(count) checkpoint(s) saved · later progress is not saved"
            case .failed: return committed == nil ? "Save failed · relaunch with a new slot" : "Second save failed · verify previous checkpoint"
            case .ended: return "No checkpoint saved · relaunch with a new slot"
            }
        }

        var finished: Bool { if case .saved = saveState { return true }; return false }
        var hasFailed: Bool { if case .failed = saveState { return true }; return false }
        var savedCount: Int { settle(); return count }
        func reject() { failed = true }
        func reset() { ended = true }

        func requested(_ scene: SceneSnapshot, world: LiveWorld?, failed: Bool) -> Bool {
            settle()
            guard ticket == nil, count < 2, !self.failed, !ended, !failed, let world, world.tick > seed.tick,
                  world.tick - seed.tick <= 3600 else { return false }
            if let previous = committed?.pages[1]?.tick {
                guard world.tick > previous, world.tick - previous >= 10 else { return false }
            }
            return scene.driving && !scene.goalReached && scene.car.position.y <= Float(seed.border)
                && abs(scene.car.heading) >= 0.02 && scene.speed > 0
        }

        func submit(data: Data, tick: UInt64, snapshot: SceneSnapshot, world: LiveWorld) -> EngineJobHandle<Void>? {
            settle()
            guard requested(snapshot, world: world, failed: false), tick == world.tick else {
                failed = true; return nil
            }
            do {
                let bytes = Self.magic + seed.checkpoint + data
                let group = try WorldStateGroup([world.depot, world.district], simulation: bytes)
                let frozen = seed
                let accepted = try writer.submit(group, replacing: committed, validatingSimulation: { bytes, group in
                    _ = try Self.validate(bytes, group: group, source: frozen)
                })
                pending = group
                ticket = accepted
                return accepted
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

}
