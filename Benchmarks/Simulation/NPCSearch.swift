import AegisCore
import Dispatch
import AegisAssets
import Foundation

// Both paths sense every tick, perform the same frontier work and publish a
// complete decision table. The direct comparison knows the schedule in advance.
let initial = NPCDecision(memoryCapacity: 1, memoryTicks: 512, sightRadius: 16, cosHalfFOV: 0)!
let grid = NPCNavigationGrid(revision: 1, width: 16, height: 1,
                             walkable: Array(repeating: true, count: 16), blockers: [])!
let stimuli = [NPCDecision.Stimulus(id: 100, cell: [15, 0], visible: true, hearingRadius: 0, strength: 1)]
let input = NPCDecisionBatch.Input(observer: .zero, facing: [1, 0], stimuli: stimuli, grid: grid)
let path = NPCDecision.Route.path((0..<16).map { [$0, 0] })
let ids = Array(UInt64(0)..<64)

func trial(shared: Bool) throws -> [UInt64] {
    var actors = Dictionary(uniqueKeysWithValues: ids.map { ($0, initial) })
    var batch = NPCDecisionBatch()
    var samples: [UInt64] = []
    for tick: UInt64 in 1...256 {
        let start = DispatchTime.now().uptimeNanoseconds
        let decisions: [UInt64: NPCDecision.Result]
        if shared {
            let report = try batch.advance(tick: tick, actors: &actors, maximumSearches: 1,
                maximumExpansions: 4, input: { _ in input },
                hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
            precondition(report.searches == 1 && report.expansions == (tick <= 192 ? 4 : 3))
            decisions = report.decisions
        } else {
            var staged = actors
            var results: [UInt64: NPCDecision.Result] = [:]
            for id in ids {
                results[id] = try staged[id]!.advance(tick: tick, observer: input.observer,
                    facing: input.facing, stimuli: stimuli, grid: grid,
                    routeExpansionBudget: id == (tick - 1) % 64 ? 4 : 0,
                    hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
            }
            actors = staged
            decisions = results
        }
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        for id in ids {
            let decision = decisions[id]!
            precondition(decision.attention?.observedAt == tick && decision.sightChecks == 1)
            precondition(decision.route == (tick > 192 + id ? path : .deferred))
        }
    }
    return samples
}

// The first 63 observers hear a target across a closed passage. The
// last has a clear lane. At tick 65 all lanes open without another cue.
func disconnectedTrial(precheck: Bool) throws -> [UInt64] {
    let closed = NPCNavigationGrid(revision: 2, width: 16, height: 1,
        walkable: Array(repeating: true, count: 16), blockers: [[14, 0]])!
    let cue = NPCDecision.Stimulus(id: 100, cell: [15, 0], visible: false, hearingRadius: 16, strength: 1)
    var actors = Dictionary(uniqueKeysWithValues: ids.map { ($0, initial) })
    var batch = NPCDecisionBatch(precheckReachability: precheck)
    var samples = [UInt64]()
    for tick: UInt64 in 1...128 {
        let start = DispatchTime.now().uptimeNanoseconds
        let report = try batch.advance(tick: tick, actors: &actors, maximumSearches: 1,
            maximumExpansions: 16, input: { id in
                .init(observer: .zero, facing: [1, 0], stimuli: tick == 1 ? [cue] : [],
                      grid: id == 63 || tick > 64 ? grid : closed)
            }, hasLineOfSight: { _, _, _ in false }, utility: { _, _, _ in 1 })
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        let idle = tick == 128 || (precheck && tick > 1 && tick <= 64)
        precondition(report.searches == (idle ? 0 : 1))
        for id in ids {
            let decision = report.decisions[id]!
            precondition(decision.attention?.observedAt == 1)
            if id == 63 {
                precondition(decision.route == (precheck || tick >= 64 ? path : .deferred))
            } else if tick <= 64 {
                precondition(decision.route == (precheck || tick == id + 1 ? .unreachable : .deferred))
            } else {
                precondition(decision.route == (tick >= 65 + id ? path : .deferred))
            }
        }
    }
    return samples
}

// The original 66-byte probe record assumed one fixed lane. New saves
// use the public per-actor record. World pages still own observations.
func restartTrial(recording: Bool, directory: URL) throws {
    typealias Progress = NPCDecisionBatch.Progress
    let invalid = NPCDecision.Failure.invalidInput
    let cut: UInt64 = 211
    let contentID: UInt64 = 0x4e50434c414e4501
    var actors = Dictionary(uniqueKeysWithValues: ids.map { ($0, initial) })
    var batch = NPCDecisionBatch(precheckReachability: true)
    var samples = [UInt64]()
    func step(_ tick: UInt64) throws {
        let start = DispatchTime.now().uptimeNanoseconds
        let report = try batch.advance(tick: tick, actors: &actors, maximumSearches: 1,
            maximumExpansions: 4, input: { _ in
                .init(observer: .zero, facing: [1, 0], stimuli: tick == 1 ? stimuli : [], grid: grid)
            }, hasLineOfSight: { _, _, _ in true }, utility: { _, _, _ in 1 })
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        guard report.searches == (tick == 257 ? 0 : 1),
              report.expansions == (tick <= 192 ? 4 : tick <= 256 ? 3 : 0) else { throw invalid }
        for id in ids {
            guard let decision = report.decisions[id], decision.attention?.observedAt == 1,
                  decision.attention?.id == 100, decision.sightChecks == (tick == 1 ? 1 : 0),
                  decision.route == (tick > 192 + id ? path : .deferred) else { throw invalid }
        }
    }

    func decode(_ bytes: Data, _ group: WorldStateGroup) throws -> (NPCDecisionBatch, [UInt64: NPCDecision]) {
        guard group.pages.count == 8 else { throw invalid }
        let legacy = bytes.count == 66 && bytes.first == 1
        if legacy && bytes[1] != 18 { throw invalid }
        var minds = [UInt64: NPCDecision]()
        var records = [Progress.Actor]()
        for id in ids {
            let count: UInt8 = id <= 18 ? 0 : 12
            guard !legacy || bytes[2 + Int(id)] == count,
                  let page = group.pages[id / 8], page.tick == cut, page.deltas.count == 8,
                  page.deltas[id] == .init(cell: 0, value: 0),
                  let knowledge = page.knowledge[id], knowledge.tick == cut,
                  knowledge.observations == [.init(id: 100, cell: [15, 0], sense: .sight,
                                                    observedAt: 1, strength: 1)],
                  let mind = NPCDecision(resuming: knowledge, in: 1, through: cut,
                                         sightRadius: 16, cosHalfFOV: 0) else { throw invalid }
            minds[id] = mind
            records.append(.init(id: id, navigation: .init(revision: 1, start: .zero,
                goal: [15, 0], pendingExpansions: count == 0 ? nil : UInt(count))))
        }
        guard let expected = Progress(tick: cut, lastServed: 18, precheckReachability: true,
                                      actors: records) else { throw invalid }
        let progress = legacy ? expected : try NPCDecisionCheckpoint.decode(bytes, contentID: contentID, tick: cut)
        guard progress == expected else { throw invalid }
        let restored = try NPCDecisionBatch(resuming: progress, actors: &minds,
            maximumExpansions: 825, grid: { _ in grid })
        return (restored, minds)
    }

    if recording {
        for tick in 1...cut { try step(tick) }
        let progress = try batch.progress(actors: actors)
        let bytes = try NPCDecisionCheckpoint.encode(progress, contentID: contentID)
        var pages = (0..<8).map { WorldStatePage(region: UInt64($0), tick: cut) }
        for record in progress.actors {
            let index = Int(record.id / 8)
            try pages[index].set(entity: record.id, cell: 0, value: 0)
            try pages[index].setKnowledge(actors[record.id]?.knowledge(in: 1), for: record.id)
        }
        let group = try WorldStateGroup(pages, simulation: bytes)
        guard mkdir(directory.path, 0o700) == 0 else { throw invalid }
        try group.save(to: CheckpointStore(directory: directory), replacing: nil,
                       validatingSimulation: { _ = try decode($0, $1) })
    } else {
        let start = DispatchTime.now().uptimeNanoseconds
        guard try WorldStateGroup.loadSimulation(from: CheckpointStore(directory: directory),
            validatingSimulation: { (batch, actors) = try decode($0, $1) }) != nil else { throw invalid }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("restore_ns", elapsed)
        guard elapsed <= 50_000_000 else { throw invalid }
    }
    for tick in (cut + 1)...257 { try step(tick) }
    let p95 = samples.sorted()[(samples.count * 95 - 1) / 100]
    print("verified through tick 257, tick_p95_ns", p95)
    guard p95 < 10_000_000 else { throw invalid }
}

// Eight regional pages each alternate seven active identities with seven
// dormant ones. Only the first observation is real. Later cues are occluded.
func rotationTrial(reverse: Bool) throws -> (times: [UInt64], ready: [SIMD2<UInt64>]) {
    let invalid = NPCDecision.Failure.invalidInput
    var pages = (0..<8).map { WorldStatePage(region: UInt64($0), tick: 0) }
    var actors = [UInt64: NPCDecision]()
    let groups = (0..<8).map { region in
        (0..<14).map { UInt64(region * 14 + $0) }
    }
    let regions = reverse ? Array(pages.indices.reversed()) : Array(pages.indices)
    for region in regions {
        for id in groups[region] {
            var mind = initial
            let cue = NPCDecision.Stimulus(id: 1000 + id, cell: [15, 0], visible: true,
                                           hearingRadius: 0, strength: 0.5)
            _ = try mind.advance(tick: 0, observer: .zero, facing: [1, 0], stimuli: [cue],
                grid: nil, routeExpansionBudget: 0, hasLineOfSight: { _, _ in true }, utility: { _, _ in 1 })
            try pages[region].set(entity: id, cell: UInt64(region), value: 0)
            try pages[region].setKnowledge(mind.knowledge(in: 1), for: id)
            if id % 14 < 7 { actors[id] = mind }
        }
    }

    let hidden = NPCDecision.Stimulus(id: 999, cell: [1, 0], visible: true, hearingRadius: 0, strength: 1)
    let request = NPCDecisionBatch.Input(observer: .zero, facing: [1, 0], stimuli: [hidden], grid: grid)
    var batch = NPCDecisionBatch()
    var samples = [UInt64]()
    var arrivals = [UInt64: Int]()
    var ready = [SIMD2<UInt64>]()
    for tick: UInt64 in 1...448 {
        let start = DispatchTime.now().uptimeNanoseconds
        let half = ((tick - 1) / 8) % 2
        let phase = (tick - 1) % 8
        if tick > 1 && phase == 0 {
            for region in regions {
                let ids = groups[region]
                let incoming = half == 0 ? ids.prefix(7) : ids.suffix(7)
                let outgoing = half == 0 ? ids.suffix(7) : ids.prefix(7)
                try pages[region].advance(to: tick - 1, maximumEvents: 1) { _, _ in throw invalid }
                try pages[region].exchangeDecisions(at: tick - 1, in: 1, actors: &actors,
                    suspending: Array(outgoing), resuming: incoming.map {
                        .init(id: $0, sightRadius: 16, cosHalfFOV: 0)
                    })
            }
        }
        let report = try batch.advance(tick: tick, actors: &actors, maximumSearches: 8,
            maximumExpansions: 120, input: { _ in request },
            hasLineOfSight: { _, _, _ in false }, utility: { _, memory, _ in memory.strength })
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        guard report.decisions.count == 56, report.searches == (phase == 7 ? 0 : 8),
              report.expansions == (phase == 7 ? 0 : 120) else { throw invalid }
        var mask = SIMD2<UInt64>.zero
        for (id, decision) in report.decisions {
            guard id < 112, (id % 14) / 7 == half, decision.attention?.id == 1000 + id,
                  decision.attention?.observedAt == 0, decision.sightChecks == 1 else { throw invalid }
            if decision.route == path {
                mask[Int(id / 64)] |= UInt64(1) << (id % 64)
                if phase == 7 { arrivals[id, default: 0] += 1 }
            } else if decision.route != .deferred {
                throw invalid
            }
        }
        guard mask.x.nonzeroBitCount + mask.y.nonzeroBitCount == min(56, Int(phase + 1) * 8)
        else { throw invalid }
        ready.append(mask)
    }
    guard arrivals.count == 112, arrivals.values.allSatisfy({ $0 == 28 }) else { throw invalid }
    return (samples.sorted(), ready)
}

func linkedTrial(pedestrians: UInt64, reverse: Bool, record: URL? = nil, restore: URL? = nil) throws {
    typealias Gate = IntersectionControl
    let invalid = Gate.Failure.invalidRequest
    let count = pedestrians + pedestrians / 2
    let arrivals = (1...count).map { Gate.Request(agent: $0, movement: $0 <= pedestrians ? 1 : 2) }
    func gate() throws -> Gate {
        try Gate(movements: [.init(id: 1, kind: .crossing, zones: 1),
                             .init(id: 2, kind: .lane, zones: 1, priority: 1)],
                 capacity: Int(count), maximumWaitTicks: 6)
    }
    var link = try Gate.Link(upstream: gate(), departure: 2, downstream: gate(), receiving: 2)
    func samples(_ active: [Gate.Permit], exit: Double) throws -> [Gate.ExitSample] {
        try active.map { permit in
            guard let plane = Gate.ExitPlane(movement: permit.movement, point: [exit, 0], outward: [1, 0])
            else { throw invalid }
            let car = permit.movement == 2
            return try .init(permit: permit, exit: plane, center: [exit + 1, car ? 1.25 : 0.5],
                             forward: [1, 0], halfLength: car ? 0.8 : 0.25, halfWidth: car ? 0.35 : 0.25)
        }
    }
    var first = [Gate.Permit]()
    var last = [Gate.Permit]()
    var times = [UInt64]()
    var finished = Set<UInt64>()
    var walker: UInt64 = 1
    var car = pedestrians + 1
    let end = count + 8
    let batch = reverse ? Array(arrivals.reversed()) : arrivals
    // At tick 7 walkers 1...5 have left, 6 occupies the first gate and
    // the first car has waited at the second gate since tick 2.
    func resume(_ data: Data) throws -> (Gate.Link, [Gate.Permit]) {
        var fresh = try Gate.Link(upstream: gate(), departure: 2, downstream: gate(), receiving: 2)
        let queue = arrivals.filter { $0.agent > 6 && $0.agent != pedestrians + 1 }
        let result = try fresh.restoreCheckpoint(data, linkID: 23, tick: 7,
            upstream: .init(occupied: [.init(agent: 6, movement: 1)], waiting: queue),
            downstream: .init(waiting: [.init(agent: pedestrians + 1, movement: 2)]))
        let order = queue.filter { $0.movement == 2 } + queue.filter { $0.movement == 1 }
        guard result.reservedBy == pedestrians + 1, result.transferred == nil,
              result.upstream.active.first?.tick == 7, result.upstream.waiting == order.map(\.agent),
              result.upstream.overdue == result.upstream.waiting, result.downstream.overdue.isEmpty,
              result.upstream.admitted.isEmpty, result.downstream.admitted.isEmpty,
              try fresh.checkpoint(linkID: 23, tick: 7) == data else { throw invalid }
        return (fresh, result.upstream.active)
    }
    if let restore {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let data = try CheckpointStore(directory: restore).load() else { throw invalid }
        (link, first) = try resume(data)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("restore_ns", elapsed)
        guard elapsed <= 50_000_000 else { throw invalid }
        finished = Set(1...5)
        walker = 7
        car = pedestrians + 2
    }
    for tick: UInt64 in (restore == nil ? 1 : 8)...end {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try link.advance(tick: tick,
            upstream: .init(green: [1, 2], arrivals: tick == 1 ? batch : [], checking: samples(first, exit: 4)),
            downstream: .init(green: [2], obstructedZones: tick <= 9 ? 1 : 0, checking: samples(last, exit: 6)))
        times.append(DispatchTime.now().uptimeNanoseconds - start)
        for permit in first where permit.movement == 1 { guard finished.insert(permit.agent).inserted else { throw invalid } }
        for permit in last { guard finished.insert(permit.agent).inserted else { throw invalid } }
        let transfer = first.first { $0.movement == 2 }?.agent
        guard result.transferred == transfer else { throw invalid }
        first = result.upstream.active
        last = result.downstream.active
        let departure = tick == 1 || (tick >= 12 && tick.isMultiple(of: 3))
        if departure {
            guard first.map(\.agent) == [car] else { throw invalid }
            car += 1
        } else if walker <= pedestrians {
            guard first.map(\.agent) == [walker] else { throw invalid }
            walker += 1
        } else if !first.isEmpty { throw invalid }
        let receiving = tick == 10 || (tick > 12 && tick % 3 == 1)
        guard last.map(\.agent) == (receiving ? [car - 1] : []),
              result.downstream.waiting == ((2...9).contains(tick) ? [pedestrians + 1] : []),
              result.downstream.overdue == ((8...9).contains(tick) ? [pedestrians + 1] : []),
              result.upstream.overdue == (tick >= 7 ? result.upstream.waiting : []) else { throw invalid }
        let live = first.map(\.agent) + last.map(\.agent) + result.upstream.waiting + result.downstream.waiting
        guard Set(live).count == live.count, finished.isDisjoint(with: live),
              live.count + finished.count == Int(count) else { throw invalid }
        if tick == 7, let record {
            let bytes = try link.checkpoint(linkID: 23, tick: tick)
            guard mkdir(record.path, 0o700) == 0 else { throw invalid }
            try CheckpointStore(directory: record).save(bytes, validate: { _ = try resume($0) })
        }
    }
    let p95 = times.sorted()[(times.count * 95 - 1) / 100]
    guard finished == Set(1...count), p95 < 10_000_000 else { throw invalid }
    print(reverse ? "reverse" : "forward", "agents", count, "drained_tick", end, "tick_p95_ns", p95)
}

if let mode = CommandLine.arguments.dropFirst().first, ["--record-linked", "--restore-linked"].contains(mode) {
    guard CommandLine.arguments.count == 4, let count = UInt64(CommandLine.arguments[2]),
          count == 30 || count == 50, !CommandLine.arguments[3].isEmpty else {
        print("Expected 30 or 50 walkers and a checkpoint directory")
        exit(1)
    }
    do {
        let directory = URL(fileURLWithPath: CommandLine.arguments[3])
        if mode == "--record-linked" {
            try linkedTrial(pedestrians: count, reverse: true, record: directory)
        } else {
            try linkedTrial(pedestrians: count, reverse: false, restore: directory)
        }
        exit(0)
    } catch {
        print("Linked crossing checkpoint rejected")
        exit(1)
    }
}

if CommandLine.arguments.dropFirst().elementsEqual(["--linked-crossing"]) {
    do {
        for walkers: UInt64 in [30, 50] {
            try linkedTrial(pedestrians: walkers, reverse: false)
            try linkedTrial(pedestrians: walkers, reverse: true)
        }
        exit(0)
    } catch {
        print("Linked crossing failed")
        exit(1)
    }
}

// Single shared zone. Independently predict the lane and pedestrian FIFO
// schedules, including three extra occupied ticks after the second car enters.
func crossingTrial(recording: Bool, directory: URL, pedestrians: UInt64) throws {
    typealias Gate = IntersectionControl
    let invalid = Gate.Failure.invalidRequest
    let population = pedestrians + pedestrians / 2
    let arrivals = (1...population).map { Gate.Request(agent: $0, movement: $0 <= pedestrians ? 1 : 2) }
    func junction() throws -> Gate {
        try Gate(movements: [.init(id: 1, kind: .crossing, zones: 1), .init(id: 2, kind: .lane, zones: 1)],
                 capacity: Int(population), maximumWaitTicks: 6)
    }
    var gate = try junction()
    var active = [Gate.Permit]()
    var nextPerson: UInt64 = 1
    var nextCar = pedestrians + 1
    var samples = [UInt64]()
    let occupant = Gate.Request(agent: pedestrians + 2, movement: 2)
    let queue = arrivals.filter { $0.movement == 1 ? $0.agent >= 4 : $0.agent > occupant.agent }
    func validate(_ data: Data) throws -> (Gate, [Gate.Permit]) {
        var candidate = try junction()
        let permits = try candidate.restoreCheckpoint(data, junctionID: 9, tick: 7,
            occupied: [occupant], waiting: queue)
        guard permits.first?.tick == 6 else { throw invalid }
        return (candidate, permits)
    }
    if !recording {
        let start = DispatchTime.now().uptimeNanoseconds
        guard let bytes = try CheckpointStore(directory: directory).load() else { throw invalid }
        (gate, active) = try validate(bytes)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        print("restore_ns", elapsed)
        guard elapsed <= 50_000_000 else { throw invalid }
        nextPerson = 4
        nextCar = pedestrians + 3
    }
    let end = population + 5
    for tick: UInt64 in (recording ? 1 : 8)...end {
        let stalled = (7...9).contains(tick)
        let lane = tick.isMultiple(of: 3)
        let start = DispatchTime.now().uptimeNanoseconds
        let report = try gate.advance(tick: tick, green: [lane ? 2 : 1],
            obstructedZones: tick == 1 ? 1 : 0, arrivals: tick == 1 ? arrivals.reversed() : [],
            cleared: stalled ? [] : active)
        samples.append(DispatchTime.now().uptimeNanoseconds - start)
        active = report.active
        if stalled {
            guard report.admitted.isEmpty, active.count == 1, active[0].agent == occupant.agent,
                  active[0].tick == 6 else { throw invalid }
        } else if tick == 1 || tick == end {
            guard active.isEmpty, report.admitted.isEmpty else { throw invalid }
        } else {
            let expected = lane ? nextCar : nextPerson
            guard active.count == 1, active == report.admitted, active[0].agent == expected,
                  active[0].tick == tick else { throw invalid }
            if lane { nextCar += 1 } else { nextPerson += 1 }
        }
        let waiting = arrivals.filter { $0.movement == 1 ? $0.agent >= nextPerson : $0.agent >= nextCar }.map(\.agent)
        guard report.waiting == waiting, report.overdue == (tick >= 7 ? waiting : []) else { throw invalid }
        if tick == 7 {
            let bytes = try gate.checkpoint(junctionID: 9, tick: tick)
            guard mkdir(directory.path, 0o700) == 0 else { throw invalid }
            try CheckpointStore(directory: directory).save(bytes, validate: { _ = try validate($0) })
        }
    }
    let p95 = samples.sorted()[(samples.count * 95 - 1) / 100]
    guard nextPerson == pedestrians + 1, nextCar == population + 1, p95 < 10_000_000 else { throw invalid }
    print("agents", population, "drained_tick", end, "tick_p95_ns", p95)
}

if CommandLine.arguments.count == 4,
   ["--record-crossing", "--restore-crossing"].contains(CommandLine.arguments[1]),
   let count = UInt64(CommandLine.arguments[2]), count == 30 || count == 50 {
    do {
        try crossingTrial(recording: CommandLine.arguments[1] == "--record-crossing",
                          directory: URL(fileURLWithPath: CommandLine.arguments[3]), pedestrians: count)
        exit(0)
    } catch {
        print("Crossing checkpoint rejected")
        exit(1)
    }
}

if CommandLine.arguments.dropFirst().elementsEqual(["--rotate"]) {
    var reference: [SIMD2<UInt64>]?
    for reverse in [false, true] {
        let (times, ready) = try rotationTrial(reverse: reverse)
        if let reference { precondition(reference == ready) }
        reference = ready
        let p95 = times[(times.count * 95 - 1) / 100]
        print(reverse ? "reverse" : "forward", "112 actors 448 ticks p95_ns", p95, "max_ns", times.last!)
        precondition(p95 < 10_000_000)
    }
    exit(0)
}

if CommandLine.arguments.count == 3, ["--record", "--restore"].contains(CommandLine.arguments[1]) {
    do {
        try restartTrial(recording: CommandLine.arguments[1] == "--record",
                         directory: URL(fileURLWithPath: CommandLine.arguments[2]))
        exit(0)
    } catch {
        print("NPC checkpoint rejected")
        exit(1)
    }
}

let disconnected = CommandLine.arguments.dropFirst().elementsEqual(["--disconnected"])
precondition(disconnected || CommandLine.arguments.count == 1)
for pair in 0...10 {
    for shared in (pair.isMultiple(of: 2) ? [false, true] : [true, false]) {
        let times = try (disconnected ? disconnectedTrial(precheck: shared) : trial(shared: shared)).sorted()
        if pair == 0 { continue }
        func percentile(_ p: Int) -> UInt64 { times[(times.count * p - 1) / 100] }
        let mode = disconnected ? (shared ? "precheck" : "search") : (shared ? "shared" : "direct")
        print(pair, mode, percentile(50), percentile(95), percentile(99), times.last!)
    }
}
