/// Serial owner for a game-selected active group. Keep the cursor with the
/// group's simulation state. Actors retain their own observations and searches.
public struct NPCDecisionBatch: Sendable {
    public struct Input: Sendable {
        public let observer: NPCDecision.Cell
        public let facing: SIMD2<Double>
        public let stimuli: [NPCDecision.Stimulus]
        public let grid: NPCNavigationGrid?

        public init(observer: NPCDecision.Cell, facing: SIMD2<Double>,
                    stimuli: [NPCDecision.Stimulus], grid: NPCNavigationGrid?) {
            self.observer = observer
            self.facing = facing
            self.stimuli = stimuli
            self.grid = grid
        }
    }

    public struct Report: Sendable, Equatable {
        public let decisions: [UInt64: NPCDecision.Result]
        public let searches: Int
        public let expansions: UInt
    }

    private var previousTick: UInt64?
    private var lastServed: UInt64?

    private let precheckReachability: Bool

    public init() { self.init(precheckReachability: false) }

    /// When enabled, return unreachable immediately if the grid proves that
    /// no scored goal is connected to the observer. This spends no search
    /// slot, even when both budgets are zero. Keep the same mode on replay.
    public init(precheckReachability: Bool) {
        self.precheckReachability = precheckReachability
    }

    /// Use a compact dictionary (at most 64 actors and capacity 256) to
    /// bound sparse iteration and copy-on-write storage during rollback.
    /// Sense for all submitted actors, even when navigation is deferred.
    /// Only an actual search spends a slot. Resume after the last actor that
    /// searched, in circular stable-ID order. Callbacks must be pure. A throw
    /// leaves every actor, the service cursor and the tick unchanged.
    public mutating func advance(tick: UInt64, actors: inout [UInt64: NPCDecision],
        maximumSearches: Int, maximumExpansions: UInt,
        input: (UInt64) throws -> Input,
        hasLineOfSight: (UInt64, NPCDecision.Cell, NPCDecision.Cell) -> Bool,
        utility: (UInt64, NPCDecision.Memory, UInt64) -> Double) throws -> Report {
        try advance(tick: tick, actors: &actors, maximumSearches: maximumSearches,
                    maximumExpansions: maximumExpansions, input: input, hasLineOfSight: hasLineOfSight,
                    utility: utility, applying: { _ in })
    }

    /// Stage the same bounded group update, then apply its report once before
    /// publishing memory, paths, service cursor and tick. A throw leaves these
    /// unchanged. Keep sensing and scoring pure. In applying, finish validation
    /// before the external step and return immediately upon success. This owner
    /// cannot undo external side effects or restore a failed physics world.
    public mutating func advance(tick: UInt64, actors: inout [UInt64: NPCDecision],
        maximumSearches: Int, maximumExpansions: UInt,
        input: (UInt64) throws -> Input,
        hasLineOfSight: (UInt64, NPCDecision.Cell, NPCDecision.Cell) -> Bool,
        utility: (UInt64, NPCDecision.Memory, UInt64) -> Double,
        applying apply: (Report) throws -> Void) throws -> Report {
        guard actors.count <= 64, actors.capacity <= 256, (0...64).contains(maximumSearches), maximumExpansions <= 4096,
              previousTick.map({ tick > $0 }) ?? true else { throw NPCDecision.Failure.invalidInput }
        let ids = actors.keys.sorted()
        let start = lastServed.flatMap { last in ids.firstIndex { $0 > last } } ?? 0
        var staged = actors
        var cursor = lastServed
        var searches = 0
        var expansions: UInt = 0
        var decisions: [UInt64: NPCDecision.Result] = [:]
        for offset in ids.indices {
            let id = ids[(start + offset) % ids.count]
            let request = try input(id)
            let remaining = searches < maximumSearches ? maximumExpansions - expansions : 0
            let outcome = try staged[id]!.measuredAdvance(tick: tick, observer: request.observer,
                facing: request.facing, stimuli: request.stimuli, grid: request.grid,
                routeExpansionBudget: remaining,
                precheckReachability: precheckReachability,
                hasLineOfSight: { hasLineOfSight(id, $0, $1) },
                utility: { utility(id, $0, $1) })
            if let spent = outcome.expansions {
                cursor = id
                searches += 1
                expansions += spent
            }
            decisions[id] = outcome.result
        }
        let report = Report(decisions: decisions, searches: searches, expansions: expansions)
        try apply(report)
        actors = staged
        previousTick = tick
        lastServed = cursor
        return report
    }
}
