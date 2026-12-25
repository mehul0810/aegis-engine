import AegisAssets
import AegisCore
import AegisPlatform
import Darwin
import Foundation
import simd

extension RegionalDrive {
    static func validSlot(_ name: String) -> Bool {
        (1...48).contains(name.utf8.count) && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// An opt-in live slot is bound to a separately validated scripted handoff.
    /// Each slot saves either driving or the diagnostic on-foot gait in the district.
    @MainActor final class LiveSave {
        private static let magic = Data("RGNLIV01".utf8)
        // This game-owned version binds rig 9003, its clip, gait and IK rules.
        // Change the version when those rules change; do not silently reinterpret saves.
        private static let footMagic = Data("RGNLIV02".utf8)
        let seed: ResumeSeed
        private let onFoot: Bool
        private let jobs: EngineJobSystem
        private let writer: WorldStateGroup.Writer
        private var ticket: EngineJobHandle<Void>?
        private var pending: WorldStateGroup?
        private var committed: WorldStateGroup?
        private var count = 0
        private(set) var failed = false
        private var ended = false

        init(seed: ResumeSeed, slot: String, onFoot: Bool = false) throws {
            guard !seed.snapshot.goalReached, seed.snapshot.driving, validSlot(slot) else { throw Failure.checkpoint }
            if onFoot {
                var probe = StreetSimulation(layout: seed.layout)
                try probe.restoreCheckpoint(seed.checkpoint, contentID: seed.contentID, tick: seed.tick)
                for _ in 0..<90 {
                    if probe.snapshot.speed == 0 || probe.snapshot.goalReached { break }
                    probe.advance(elapsed: StreetSimulation.fixedStep, controls: Controls())
                }
                guard probe.snapshot.speed == 0, !probe.snapshot.goalReached else { throw Failure.route }
            }
            guard mkdir(slot, 0o700) == 0 else { throw Failure.checkpoint }
            self.seed = seed
            self.onFoot = onFoot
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
            case .waiting: return onFoot ? "Exit and walk within district to save" : "Steer within district to save"
            case .saving: return "Saving · wait before quitting"
            case .saved:
                if count == 1 && !ended { return "Checkpoint 1 saved · continue moving for a second" }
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

        func requested(_ scene: SceneSnapshot, world: LiveWorld?, failed: Bool, gait: CourierMotion.Gait? = nil) -> Bool {
            settle()
            guard ticket == nil, count < 2, !self.failed, !ended, !failed, let world, world.tick > seed.tick,
                  world.tick - seed.tick <= 3600 else { return false }
            if let previous = committed?.pages[1]?.tick {
                guard world.tick > previous, world.tick - previous >= 10 else { return false }
            }
            guard !scene.goalReached, scene.car.position.y <= Float(seed.border) else { return false }
            if onFoot { return !scene.driving && scene.speed == 0 && scene.player.position.y <= Float(seed.border) && gait != nil }
            return scene.driving && abs(scene.car.heading) >= 0.02 && scene.speed > 0
        }

        func submit(data: Data, tick: UInt64, snapshot: SceneSnapshot, world: LiveWorld,
                    gait: CourierMotion.Gait? = nil) -> EngineJobHandle<Void>? {
            settle()
            guard requested(snapshot, world: world, failed: false, gait: gait), tick == world.tick else {
                failed = true; return nil
            }
            do {
                var bytes = (onFoot ? Self.footMagic : Self.magic) + seed.checkpoint + data
                if let gait, onFoot {
                    var phase = gait.phase.bitPattern.bigEndian
                    withUnsafeBytes(of: &phase) { bytes.append(contentsOf: $0) }
                    bytes.append(gait.eighths)
                }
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

        nonisolated static func unpack(_ bytes: Data) throws -> (Data, CourierMotion.Gait?) {
            let foot = bytes.count == 189 && bytes.prefix(8) == Data("RGNLIV02".utf8)
            guard foot || (bytes.count == 184 && bytes.prefix(8) == Data("RGNLIV01".utf8)) else { throw Failure.mismatch }
            let current = Data(bytes.dropFirst(96).prefix(88))
            guard foot else { return (current, nil) }
            let bits = bytes.dropFirst(184).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard let eighths = bytes.last, let gait = CourierMotion.Gait(phase: Float(bitPattern: bits), eighths: eighths)
            else { throw Failure.mismatch }
            return (current, gait)
        }

        nonisolated static func validate(_ bytes: Data, group: WorldStateGroup, source: ResumeSeed) throws -> StreetSimulation {
            let (current, gait) = try unpack(bytes)
            guard
                  Data(bytes.dropFirst(8).prefix(88)) == source.checkpoint,
                  !source.snapshot.goalReached, source.snapshot.driving,
                  var depot = source.group.pages[1], var district = source.group.pages[2],
                  let target = group.pages[1]?.tick, target > source.tick, target - source.tick <= 3600,
                  group.pages[2]?.tick == target else { throw Failure.mismatch }
            var sim = StreetSimulation(layout: source.layout)
            do { try sim.restoreCheckpoint(current, contentID: source.contentID, tick: target) }
            catch { throw Failure.mismatch }
            let scene = sim.snapshot
            guard !scene.goalReached, scene.car.position.y <= Float(source.border),
                  simd_distance(scene.car.position, source.layout.goal) >= 3,
                  current[86] == 0 else { throw Failure.mismatch }
            if let gait {
                let offset = scene.player.position - scene.car.position
                let forward = scene.car.forward, side = SIMD2<Float>(-forward.y, forward.x)
                guard !scene.driving, scene.speed == 0,
                      scene.player.position.y <= Float(source.border),
                      UInt64(gait.eighths) <= target - source.tick - 1,
                      abs(simd_dot(offset, forward)) > 2.38 || abs(simd_dot(offset, side)) > 1.22
                else { throw Failure.mismatch }
            } else {
                guard scene.driving, abs(scene.car.heading) >= 0.02, scene.speed > 0 else { throw Failure.mismatch }
            }
            guard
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
            let (current, gait) = try unpack(bytes)
            return ResumeSeed(layout: source.layout, border: source.border, checkpoint: current,
                              contentID: source.contentID, tick: tick, snapshot: sim.snapshot, group: group,
                              fallback: false, gait: gait)
        }
    }

}
