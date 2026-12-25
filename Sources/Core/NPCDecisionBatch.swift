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
        /// All submitted stimuli, including those not selected for sight checks.
        public let stimuli: Int
    }

    public enum BudgetFailure: Swift.Error, Equatable { case perceptionCapacity }
    public static let maximumStimuliPerBatch = 4096
    package static let maximumActors = 64

    package static func accepts(_ actors: [UInt64: NPCDecision]) -> Bool {
        actors.count <= maximumActors && actors.capacity <= 256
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

    /// Store with the same tick's actor knowledge. The last actor served may
    /// have left the roster on a later tick without any new searches.
    public struct Progress: Sendable, Equatable {
        public struct Actor: Sendable, Equatable {
            public let id: UInt64
            public let navigation: NPCDecision.NavigationProgress?

            public init(id: UInt64, navigation: NPCDecision.NavigationProgress?) {
                self.id = id
                self.navigation = navigation
            }
        }

        public let tick: UInt64
        public let lastServed: UInt64?
        public let precheckReachability: Bool
        public let actors: [Actor]

        public init?(tick: UInt64, lastServed: UInt64?, precheckReachability: Bool, actors: [Actor]) {
            guard actors.count <= NPCDecisionBatch.maximumActors,
                  zip(actors, actors.dropFirst()).allSatisfy({ $0.0.id < $0.1.id })
            else { return nil }
            self.tick = tick
            self.lastServed = lastServed
            self.precheckReachability = precheckReachability
            self.actors = actors.capacity > 256 ? actors.map { $0 } : actors
        }
    }

    /// Capture immediately after a successful batch, before changing membership.
    public func progress(actors: [UInt64: NPCDecision]) throws -> Progress {
        guard let tick = previousTick, Self.accepts(actors) else {
            throw NPCDecision.Failure.invalidInput
        }
        let records = try actors.keys.sorted().map { id in
            Progress.Actor(id: id, navigation: try actors[id]!.navigationProgress(at: tick))
        }
        guard let result = Progress(tick: tick, lastServed: lastServed,
                                    precheckReachability: precheckReachability, actors: records)
        else { throw NPCDecision.Failure.invalidInput }
        return result
    }

    /// Restore off the tick path after resuming each actor's matching knowledge.
    /// Publish only if the entire group fits. Supply a pure grid lookup.
    public init(resuming progress: Progress, actors: inout [UInt64: NPCDecision],
                maximumExpansions: UInt, grid: (UInt64) throws -> NPCNavigationGrid?) throws {
        guard actors.count == progress.actors.count, Self.accepts(actors),
              maximumExpansions <= UInt(Self.maximumActors) * UInt(WalkabilityTile.maximumCellCount) else {
            throw NPCDecision.Failure.invalidInput
        }
        var remaining = maximumExpansions
        var staged = actors
        for record in progress.actors {
            guard var actor = actors[record.id] else { throw NPCDecision.Failure.invalidInput }
            let tile = record.navigation == nil ? nil : try grid(record.id)
            if progress.precheckReachability, let navigation = record.navigation {
                guard let tile, let start = tile.regions[navigation.start],
                      start == tile.regions[navigation.goal] else { throw NPCDecision.Failure.invalidInput }
            }
            try actor.rebuildNavigation(record.navigation, at: progress.tick, grid: tile, remaining: &remaining)
            staged[record.id] = actor
        }
        self.init(precheckReachability: progress.precheckReachability)
        previousTick = progress.tick
        lastServed = progress.lastServed
        actors = staged
    }

    /// Use a compact dictionary (at most 64 actors and capacity 256) to
    /// bound sparse iteration and copy-on-write storage during rollback.
    /// Sense for all submitted actors, even when navigation is deferred.
    /// Only an actual search spends a slot. Resume after the last actor that
    /// searched, in circular stable-ID order. Callbacks must be pure. A throw
    /// leaves every actor, the service cursor and the tick unchanged.
    public mutating func advance(tick: UInt64, actors: inout [UInt64: NPCDecision],
        maximumSearches: Int, maximumExpansions: UInt,
        maximumStimuli: Int = NPCDecisionBatch.maximumStimuliPerBatch,
        input: (UInt64) throws -> Input,
        hasLineOfSight: (UInt64, NPCDecision.Cell, NPCDecision.Cell) -> Bool,
        utility: (UInt64, NPCDecision.Memory, UInt64) -> Double) throws -> Report {
        try advance(tick: tick, actors: &actors, maximumSearches: maximumSearches,
                    maximumExpansions: maximumExpansions, maximumStimuli: maximumStimuli,
                    input: input, hasLineOfSight: hasLineOfSight,
                    utility: utility, applying: { _ in })
    }

    /// Stage the same bounded group update, then apply its report once before
    /// publishing memory, paths, service cursor and tick. A throw leaves these
    /// unchanged. Keep sensing and scoring pure. In applying, finish validation
    /// before the external step and return immediately upon success. This owner
    /// cannot undo external side effects or restore a failed physics world.
    public mutating func advance(tick: UInt64, actors: inout [UInt64: NPCDecision],
        maximumSearches: Int, maximumExpansions: UInt,
        maximumStimuli: Int = NPCDecisionBatch.maximumStimuliPerBatch,
        input: (UInt64) throws -> Input,
        hasLineOfSight: (UInt64, NPCDecision.Cell, NPCDecision.Cell) -> Bool,
        utility: (UInt64, NPCDecision.Memory, UInt64) -> Double,
        applying apply: (Report) throws -> Void) throws -> Report {
        guard Self.accepts(actors), (0...Self.maximumActors).contains(maximumSearches), maximumExpansions <= 4096,
              (0...Self.maximumStimuliPerBatch).contains(maximumStimuli),
              previousTick.map({ tick > $0 }) ?? true else { throw NPCDecision.Failure.invalidInput }
        let ids = actors.keys.sorted()
        let start = lastServed.flatMap { last in ids.firstIndex { $0 > last } } ?? 0
        var staged = actors
        var cursor = lastServed
        var searches = 0
        var expansions: UInt = 0
        var stimuli = 0
        var decisions: [UInt64: NPCDecision.Result] = [:]
        for offset in ids.indices {
            let id = ids[(start + offset) % ids.count]
            let request = try input(id)
            guard request.stimuli.count <= 64 else { throw NPCDecision.Failure.invalidInput }
            guard request.stimuli.count <= maximumStimuli - stimuli else { throw BudgetFailure.perceptionCapacity }
            stimuli += request.stimuli.count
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
        let report = Report(decisions: decisions, searches: searches, expansions: expansions, stimuli: stimuli)
        try apply(report)
        actors = staged
        previousTick = tick
        lastServed = cursor
        return report
    }
}
