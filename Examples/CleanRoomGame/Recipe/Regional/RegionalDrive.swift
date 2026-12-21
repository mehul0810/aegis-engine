import AegisAssets
import AegisCore
import Darwin
import Foundation

/// Game-authored courier objective. Fixed inputs reconstruct the vehicle up
/// to the crossing. The save owns the assignment, future event and recipient.
@main
enum RegionalDrive {
    enum Failure: String, Error { case usage, resources, route, checkpoint, mismatch }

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

    static func run(_ args: [String]) throws -> Report {
        let mode = args.first ?? ""
        guard args.isEmpty || args == ["--inspect"] ||
            (args.count == 2 && ["--save", "--resume"].contains(mode) &&
             (1...48).contains(args[1].utf8.count) && args[1].utf8.allSatisfy {
                 (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
             }) else { throw Failure.usage }
        let goal: Float
        do { goal = try RouteGoal.load() } catch { throw Failure.resources }
        let border = try boundary()
        let layout = StreetLayout(footprint: Bounds([-12, -26], [12, 12]), buildings: [],
                                  playerStart: [0, 7], carStart: [0, 2], goal: [0, goal])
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
            sim.advance(elapsed: StreetSimulation.fixedStep, controls: controls)
            tick += 1
        }
        for _ in 0..<45 { advance(Controls(throttle: 1)) }
        advance(Controls(interact: true))
        guard sim.snapshot.driving else { throw Failure.route }

        var depot = WorldStatePage(region: 1, tick: tick)
        try depot.set(entity: 1, cell: 1, value: 0)
        try depot.set(entity: 2, cell: 1, value: Int64(border))
        let assignment = try depot.beginActivity(for: 1, id: 1, goal: 1, target: 7)
        try depot.advanceActivity(assignment)
        while tick < 417 && sim.snapshot.car.position.y > Float(border) {
            advance(Controls(throttle: 1))
        }
        guard tick < 417, !sim.snapshot.goalReached else { throw Failure.route }
        crossing = tick
        try depot.advance(to: tick, maximumEvents: 1) { _, _ in throw Failure.route }
        try depot.set(entity: 1, cell: 1, value: Int64(sim.snapshot.car.position.y.bitPattern))
        try depot.enqueue(id: 1, tick: tick + 1, entity: 1, value: 1)
        var district = WorldStatePage(region: 2, tick: tick)
        try district.set(entity: 7, cell: 2, value: Int64(goal))
        let prior = try WorldStateGroup([depot, district])
        var active = prior
        try active.transfer(entity: 1, from: 1, to: 2, cell: 2, observationSpace: 1)
        if args.count == 2 {
            if mode == "--save" && mkdir(args[1], 0o700) != 0 { throw Failure.checkpoint }
            let store = try CheckpointStore(directory: URL(fileURLWithPath: args[1], isDirectory: true))
            if mode == "--save" {
                try prior.save(to: store, replacing: nil)
                try active.save(to: store, replacing: prior)
                return report("saved", owner: 2, delivered: 0)
            }
            guard var saved = try WorldStateGroup.load(from: store) else { throw Failure.checkpoint }
            if saved == prior {
                try saved.transfer(entity: 1, from: 1, to: 2, cell: 2, observationSpace: 1)
                fallback = true
            }
            guard saved == active else { throw Failure.mismatch }
            active = saved
        }
        guard active.pages[1]?.deltas[1] == nil, var owner = active.pages[2],
              let task = owner.actorStates[1]?.activity, task.target == 7, task.step == 1,
              let recipient = owner.deltas[task.target], recipient.value == Int64(goal)
        else { throw Failure.route }
        while tick < 417 && !sim.snapshot.goalReached {
            advance(Controls(throttle: 1))
            try owner.advance(to: tick, maximumEvents: 1) { event, _ in event.value }
        }
        guard sim.snapshot.goalReached, owner.pending.isEmpty, owner.deltas[1]?.value == 1,
              owner.deltas[1]?.cell == recipient.cell else { throw Failure.route }
        try owner.finishActivity(task, relationship: 1)
        guard let count = owner.actorStates[1]?.relationships[task.target] else { throw Failure.route }
        return report("completed", owner: owner.region, delivered: count)
    }

    static func main() {
        do {
            let result = try run(Array(CommandLine.arguments.dropFirst()))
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
