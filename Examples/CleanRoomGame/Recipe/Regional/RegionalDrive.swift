import AegisAssets
import AegisCore
import Darwin
import Foundation

/// Game-authored courier objective. Restore vehicle motion and ownership together.
@main
enum RegionalDrive {
    enum Failure: String, Error { case usage, resources, route, checkpoint, mismatch, nativeStartup, render }

    struct Report: Encodable {
        let schemaVersion = 2
        let status: String
        let goalZMeters: Float
        let handoffZMeters: Int
        let crossingStep: UInt64
        let steps: UInt64
        let vehicleZMeters: Float
        let owner: UInt64
        let deliveries: Int64
        let fallback: Bool
    }

    struct ResumeSeed: Sendable {
        let layout: StreetLayout
        let border: Int
        let checkpoint: Data
        let contentID: UInt64
        let tick: UInt64
        let snapshot: SceneSnapshot
        let group: WorldStateGroup
        let fallback: Bool
        var gait: CourierMotion.Gait? = nil
    }

    static func validSlot(_ name: String) -> Bool {
        (1...48).contains(name.utf8.count) && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func boundary() throws -> Int {
        guard let url = Bundle.module.url(forResource: "handoff", withExtension: "txt")
        else { throw Failure.resources }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.resources }
        defer { close(fd) }
        var info = stat()
        var bytes = [UInt8](repeating: 0, count: 3)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 2,
              read(fd, &bytes, 3) == 2, bytes[0] == 45, (49...53).contains(bytes[1])
        else { throw Failure.resources }
        return 48 - Int(bytes[1])
    }

    static func loadRoute() throws -> (StreetLayout, Int) {
        let goal: Float
        do { goal = try RouteGoal.load() } catch { throw Failure.resources }
        let border = try boundary()
        let layout = StreetLayout(footprint: Bounds([-12, -26], [12, 12]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 2], goal: [0, goal])
        return (layout, border)
    }

    static func run(_ args: [String], onStep: (SceneSnapshot) -> Void = { _ in },
                    observe: (SceneSnapshot) -> Void = { _ in },
                    onRestored: (ResumeSeed) -> Void = { _ in }) throws -> Report {
        let mode = args.first ?? ""
        guard args.isEmpty || args == ["--inspect"] ||
            (args.count == 2 && ["--save", "--resume", "--finish", "--inspect-save"].contains(mode) &&
             validSlot(args[1])) else { throw Failure.usage }
        let (layout, border) = try loadRoute()
        let goal = layout.goal.y
        var sim = StreetSimulation(layout: layout)
        var tick: UInt64 = 0
        var crossing: UInt64 = 0
        var fallback = false
        func report(_ status: String, owner: UInt64, delivered: Int64) -> Report {
            Report(status: status, goalZMeters: goal, handoffZMeters: border, crossingStep: crossing,
                   steps: tick, vehicleZMeters: sim.snapshot.car.position.y, owner: owner,
                   deliveries: delivered, fallback: fallback)
        }
        if mode == "--inspect" { return report("ready", owner: 1, delivered: 0) }
        func advance(_ controls: Controls) {
            sim.advance(elapsed: StreetSimulation.fixedStep, controls: controls, onStep: onStep)
            tick += 1
        }
        // Version the route rules separately from the two bounded parameters.
        let contentID = 0x10000 | (UInt64(-goal) << 8) | UInt64(-border)
        let restoring = mode == "--resume" || mode == "--finish" || mode == "--inspect-save"
        let store = try restoring ? CheckpointStore(directory: URL(fileURLWithPath: args[1], isDirectory: true)) : nil

        func driveToBoundary() throws {
            observe(sim.snapshot)
            for _ in 0..<45 { advance(Controls(throttle: 1)) }
            advance(Controls(interact: true))
            guard sim.snapshot.driving else { throw Failure.route }
            observe(sim.snapshot)
            while tick < 417 && sim.snapshot.car.position.y > Float(border) {
                advance(Controls(throttle: 1))
            }
            guard tick < 417, !sim.snapshot.goalReached else { throw Failure.route }
            crossing = tick
            observe(sim.snapshot)
        }

        // Recreate only the assignment and event ledger, never vehicle motion.
        func handoff(at step: UInt64, z: Float, record: Data?) throws -> WorldStateGroup {
            var depot = WorldStatePage(region: 1, tick: 46)
            try depot.set(entity: 1, cell: 1, value: 0)
            try depot.set(entity: 2, cell: 1, value: Int64(border))
            let assignment = try depot.beginActivity(for: 1, id: 1, goal: 1, target: 7)
            try depot.advanceActivity(assignment)
            try depot.advance(to: step, maximumEvents: 1) { _, _ in throw Failure.route }
            try depot.set(entity: 1, cell: 1, value: Int64(z.bitPattern))
            try depot.enqueue(id: 1, tick: step + 1, entity: 1, value: 1)
            var district = WorldStatePage(region: 2, tick: step)
            try district.set(entity: 7, cell: 2, value: Int64(goal))
            if let record { return try WorldStateGroup([depot, district], simulation: record) }
            return try WorldStateGroup([depot, district])
        }
        func transferred(_ prior: WorldStateGroup) throws -> WorldStateGroup {
            var active = prior
            try active.transfer(entity: 1, from: 1, to: 2, cell: 2, observationSpace: 1)
            return active
        }
        func completed(_ active: WorldStateGroup, district: WorldStatePage, at end: UInt64,
                       record: Data) throws -> WorldStateGroup {
            var owner = district
            guard var depot = active.pages[1],
                  let task = owner.actorStates[1]?.activity, task.target == 7, task.step == 1,
                  let recipient = owner.deltas[7], recipient.value == Int64(goal)
            else { throw Failure.route }
            try depot.set(entity: 3, cell: 1, value: Int64(depot.tick))
            try depot.advance(to: end, maximumEvents: 1) { _, _ in throw Failure.route }
            try owner.advance(to: end, maximumEvents: 1) { event, _ in event.value }
            guard owner.pending.isEmpty, owner.deltas[1]?.value == 1,
                  owner.deltas[1]?.cell == recipient.cell else { throw Failure.route }
            try owner.finishActivity(task, relationship: 1)
            guard owner.actorStates[1]?.relationships[7] == 1 else { throw Failure.route }
            return try WorldStateGroup([depot, owner], simulation: record)
        }

        // In this straight lane the car accelerates at 6 m/s² from rest
        // through at most 159 drive ticks, before reaching the speed cap.
        // Sum the semi-implicit steps independently of the stored motion.
        func referenceZ(_ n: Int) -> Double { 2 - Double(n * (n + 1)) / 1200 }
        func firstCrossing(_ n: Int, threshold: Float) -> Bool {
            (1...159).contains(n) && referenceZ(n) <= Double(threshold)
                && referenceZ(n - 1) > Double(threshold)
        }
        func decode(_ bytes: Data, _ group: WorldStateGroup) throws -> StreetSimulation {
            guard let depot = group.pages[1], (47...417).contains(depot.tick) else { throw Failure.mismatch }
            var candidate = StreetSimulation(layout: layout)
            do { try candidate.restoreCheckpoint(bytes, contentID: contentID, tick: depot.tick) }
            catch { throw Failure.mismatch }
            let state = candidate.snapshot
            let z = state.car.position.y
            let threshold = state.goalReached ? goal + 3 : Float(border)
            let n = Int(depot.tick) - 46
            guard firstCrossing(n, threshold: threshold),
                  abs(Double(z) - referenceZ(n)) < 0.002, abs(Double(state.speed) - Double(n) / 10) < 0.002,
                  abs(state.player.position.y - 4.525) < 0.0001,
                  // AEGSTR01: whole steps, no held or pending interaction.
                  bytes[48..<56].allSatisfy({ $0 == 0 }), bytes.suffix(2).allSatisfy({ $0 == 0 }),
                  state.driving, state.car.position.x == 0, state.car.heading == 0,
                  state.player.position.x == 0, state.player.heading == 0,
                  z <= threshold, z + state.speed * Float(StreetSimulation.fixedStep) > threshold,
                  !state.goalReached || z < threshold else { throw Failure.mismatch }
            if state.goalReached {
                guard let savedStep = depot.deltas[3]?.value, savedStep > 46, savedStep < Int64(depot.tick),
                      firstCrossing(Int(savedStep) - 46, threshold: Float(border))
                else { throw Failure.mismatch }
                // The scheduled event overwrites the crossing Z on delivery.
                let prior = try handoff(at: UInt64(savedStep), z: 0, record: bytes)
                let expected = try transferred(prior)
                guard let district = expected.pages[2],
                      try completed(expected, district: district, at: depot.tick, record: bytes) == group
                else { throw Failure.mismatch }
            } else {
                let prior = try handoff(at: depot.tick, z: z, record: bytes)
                guard try group == prior || group == transferred(prior) else { throw Failure.mismatch }
            }
            return candidate
        }
        func validate(_ data: Data, _ group: WorldStateGroup) throws { _ = try decode(data, group) }

        let active: WorldStateGroup
        var previous: WorldStateGroup?
        var restored: ResumeSeed?
        if let store {
            guard let payload = try store.load() else { throw Failure.checkpoint }
            let saved: WorldStateGroup
            if payload.starts(with: "AEGGRP01".utf8) {
                // Only a page-only legacy generation lacks simulation bytes.
                guard let legacy = try WorldStateGroup.load(from: store) else { throw Failure.checkpoint }
                try driveToBoundary()
                let prior = try handoff(at: crossing, z: sim.snapshot.car.position.y, record: nil)
                guard try legacy == prior || legacy == transferred(prior) else { throw Failure.mismatch }
                saved = legacy
            } else {
                guard let group = try WorldStateGroup.loadSimulation(from: store, validatingSimulation: validate),
                      let bytes = group.simulation, let depot = group.pages[1] else { throw Failure.checkpoint }
                sim = try decode(bytes, group)
                tick = depot.tick
                if sim.snapshot.goalReached {
                    guard let value = depot.deltas[3]?.value else { throw Failure.mismatch }
                    crossing = UInt64(value)
                    if mode == "--resume" {
                        onRestored(ResumeSeed(layout: layout, border: border, checkpoint: bytes, contentID: contentID, tick: tick,
                                              snapshot: sim.snapshot, group: group, fallback: false))
                    }
                    return report("completed", owner: 2, delivered: 1)
                }
                crossing = tick
                saved = group
            }
            previous = saved
            fallback = saved.pages[1]?.deltas[1] != nil
            if mode == "--inspect-save" {
                return report("saved", owner: fallback ? 1 : 2, delivered: 0)
            }
            active = try fallback ? transferred(saved) : saved
            if mode == "--resume" {
                let bytes: Data
                if let savedBytes = saved.simulation { bytes = savedBytes }
                else { bytes = try sim.checkpoint(contentID: contentID, tick: tick) }
                restored = ResumeSeed(layout: layout, border: border, checkpoint: bytes,
                                      contentID: contentID, tick: tick, snapshot: sim.snapshot,
                                      group: active, fallback: fallback)
            }
        } else {
            try driveToBoundary()
            let bytes = try sim.checkpoint(contentID: contentID, tick: tick)
            let prior = try handoff(at: crossing, z: sim.snapshot.car.position.y, record: bytes)
            active = try transferred(prior)
            if mode == "--save" {
                guard mkdir(args[1], 0o700) == 0 else { throw Failure.checkpoint }
                let output = try CheckpointStore(directory: URL(fileURLWithPath: args[1], isDirectory: true))
                try prior.save(to: output, replacing: nil, validatingSimulation: validate)
                try active.save(to: output, replacing: prior, validatingSimulation: validate)
                return report("saved", owner: 2, delivered: 0)
            }
        }
        guard var district = active.pages[2] else { throw Failure.route }
        while tick < 417 && !sim.snapshot.goalReached {
            advance(Controls(throttle: 1))
            try district.advance(to: tick, maximumEvents: 1) { event, _ in event.value }
        }
        guard sim.snapshot.goalReached else { throw Failure.route }
        observe(sim.snapshot)
        let record = try sim.checkpoint(contentID: contentID, tick: tick)
        let final = try completed(active, district: district, at: tick, record: record)
        if mode == "--finish", let store, let previous {
            try final.save(to: store, replacing: previous, validatingSimulation: validate)
        } else {
            try validate(record, final)
        }
        if let restored { onRestored(restored) }
        return report("completed", owner: 2, delivered: 1)
    }

    @MainActor static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--play"] { try play(); return }
            if args.count == 2 && args[0] == "--play-resume" { try play(resuming: args[1]); return }
            if args.count == 3 && args[0] == "--play-save" { try play(resuming: args[1], saving: args[2]); return }
            if args.count == 3 && args[0] == "--play-save-foot" { try play(resuming: args[1], saving: args[2], onFoot: true); return }
            if args.count == 3 && args[0] == "--play-restore" { try play(liveSource: args[1], liveSlot: args[2]); return }
            if args.count == 3 && args[0] == "--live-save-check" { try checkLiveSave(source: args[1], slot: args[2]); return }
            if args.count == 3 && args[0] == "--live-no-steer-check" { try checkLiveSave(source: args[1], slot: args[2], steering: false); return }
            if args.count == 3 && args[0] == "--live-late-check" { try checkLiveSave(source: args[1], slot: args[2], late: true); return }
            if args.count == 3 && args[0] == "--live-foot-check" { try checkFootSave(source: args[1], slot: args[2]); return }
            if args.count == 3 && args[0] == "--live-single-check" { try checkLiveSave(source: args[1], slot: args[2], single: true); return }
            if args.count == 3 && args[0] == "--live-fail-second-check" { try checkLiveSave(source: args[1], slot: args[2], failSecond: true); return }
            if args.count == 3 && args[0] == "--live-inspect" { try inspectLive(source: args[1], slot: args[2]); return }
            if args.count == 2 && args[0] == "--play-resume-check" { try verifyPlayResume(args[1]); return }
            if args == ["--play-render-check"] || args.first == "--capture-cycle" || args.first == "--capture-stage" {
                try renderRoute(args)
                return
            }
            let result = try run(args)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        } catch {
            let code = (error as? Failure ?? .checkpoint).rawValue
            FileHandle.standardError.write(Data("{\"status\":\"failed\",\"code\":\"\(code)\"}\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
