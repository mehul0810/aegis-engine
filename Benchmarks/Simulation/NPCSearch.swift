import AegisCore
import Dispatch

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
