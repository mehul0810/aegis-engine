/// A bounded, caller-authored grid for one loaded navigation area. Coordinates
/// are local cells, and revision must change when walkability or blockers change.
public struct NPCNavigationGrid: Sendable {
    public typealias Cell = SIMD2<Int>
    public let revision: UInt64
    struct Layout: Sendable {
        let origin: SIMD2<Float>
        let spacing, clearance: Float
        let supports: Supports?
    }

    /// Local Y coordinates of a level support and its overhead obstruction.
    /// Each tread covers one full cell. A missing tread is a hole.
    public struct Tread: Sendable {
        public let floor, ceiling: Float

        public init(floor: Float, ceiling: Float) {
            self.floor = floor
            self.ceiling = ceiling
        }
    }

    struct SupportProfile: Sendable, Equatable {
        enum Limit: Sendable, Equatable {
            case step(Float)
            case grade(Float)
        }
        let actorHeight: Float
        let limit: Limit
    }

    struct Supports: Sendable {
        let width: Int
        let treads: [Tread?]
        let profile: SupportProfile
        let terrainOrigin: WorldPosition?
        let level: [Bool]

        func permits(_ a: Tread, _ b: Tread) -> Bool {
            if case let .step(limit) = profile.limit, abs(Double(a.floor) - Double(b.floor)) > Double(limit) {
                return false
            }
            return Double(min(a.ceiling, b.ceiling)) - Double(max(a.floor, b.floor)) >= Double(profile.actorHeight)
        }
    }
    let layout: Layout?
    let tile: WalkabilityTile
    let regions: [Cell: Int]

    public init?(revision: UInt64, width: Int, height: Int, walkable: [Bool], blockers: [Cell]) {
        self.init(revision: revision, width: width, height: height, walkable: walkable,
                  blockers: blockers, closedEdges: [])
    }

    private init?(revision: UInt64, width: Int, height: Int, walkable: [Bool], blockers: [Cell],
                  closedEdges: [UInt8], layout: Layout? = nil) {
        guard width > 0, height > 0, width <= WalkabilityTile.maximumCellCount / height,
              walkable.count == width * height, blockers.count <= 256 else { return nil }
        var available = walkable
        var unique = Set<Cell>()
        for cell in blockers {
            guard (0..<width).contains(cell.x), (0..<height).contains(cell.y), unique.insert(cell).inserted else {
                return nil
            }
            available[cell.y * width + cell.x] = false
        }
        guard let tile = WalkabilityTile(version: 1, width: width, height: height, walkable: available,
                                       closedEdges: closedEdges) else {
            return nil
        }
        self.layout = layout
        self.revision = revision
        self.tile = tile
        regions = tile.connectedRegions()
    }

    /// Build on a continuous, level floor. Origin is the first cell centre
    /// in local XZ coordinates. Obstacles are solid across the actor's height.
    /// Touching the swept square footprint blocks movement.
    public init?(revision: UInt64, width: Int, height: Int, origin: SIMD2<Float>, spacing: Float,
                 clearance: Float, obstacles: [Bounds], blockers: [Cell]) {
        self.init(revision: revision, width: width, height: height, origin: origin, spacing: spacing,
                  clearance: clearance, obstacles: obstacles, blockers: blockers, supports: nil)
    }

    /// The same rise limit applies in both directions. Include the required
    /// vertical safety margin in actorHeight. Physics still admits each move.
    public init?(revision: UInt64, width: Int, height: Int, origin: SIMD2<Float>, spacing: Float,
                 clearance: Float, obstacles: [Bounds], blockers: [Cell], treads: [Tread?],
                 actorHeight: Float, maximumStep: Float) {
        guard maximumStep.isFinite, maximumStep >= 0 else { return nil }
        let profile = SupportProfile(actorHeight: actorHeight, limit: .step(maximumStep))
        self.init(revision: revision, width: width, height: height, origin: origin, spacing: spacing,
                  clearance: clearance, obstacles: obstacles, blockers: blockers,
                  supports: Supports(width: width, treads: treads, profile: profile, terrainOrigin: nil, level: []))
    }

    /// Build on a regular square heightfield. Grade is rise per horizontal
    /// metre. Both mesh triangles must fit the limit and the local ceiling.
    public init?(revision: UInt64, heightfield tile: HeightfieldTile, maximumGrade: Float,
                 actorHeight: Float, ceiling: Float, clearance: Float, obstacles: [Bounds], blockers: [Cell]) {
        guard maximumGrade.isFinite, maximumGrade >= 0, ceiling.isFinite,
              actorHeight.isFinite, actorHeight > 0, obstacles.count <= 256, blockers.count <= 256,
              clearance.isFinite, clearance >= 0, Double(clearance) * 2 < Double(tile.spacing.x),
              tile.cellsX <= WalkabilityTile.maximumCellCount / tile.cellsZ,
              let support = tile.navigationSupport(maximumGrade: maximumGrade, actorHeight: actorHeight,
                                                   ceiling: ceiling, clearance: clearance) else { return nil }
        let profile = SupportProfile(actorHeight: actorHeight, limit: .grade(maximumGrade))
        self.init(revision: revision, width: tile.cellsX, height: tile.cellsZ, origin: tile.spacing / 2,
                  spacing: tile.spacing.x, clearance: clearance, obstacles: obstacles, blockers: blockers,
                  supports: Supports(width: tile.cellsX, treads: support.treads, profile: profile,
                                     terrainOrigin: tile.origin, level: support.level))
    }

    /// Local foot target for a traversable cell with explicit support.
    public func footPosition(at cell: Cell) -> SIMD3<Float>? {
        guard let layout, let supports = layout.supports, regions[cell] != nil,
              let tread = supports.treads[cell.y * supports.width + cell.x] else { return nil }
        let centre = layout.origin + SIMD2<Float>(cell) * layout.spacing
        return [centre.x, tread.floor, centre.y]
    }

    private init?(revision: UInt64, width: Int, height: Int, origin: SIMD2<Float>, spacing: Float,
                  clearance: Float, obstacles: [Bounds], blockers: [Cell], supports: Supports?) {
        guard width > 0, height > 0, width <= WalkabilityTile.maximumCellCount / height,
              obstacles.count <= 256, blockers.count <= 256, clearance.isFinite, clearance >= 0,
              spacing.isFinite, spacing > 0 else { return nil }
        if let supports {
            let profile = supports.profile
            guard supports.treads.count == width * height, profile.actorHeight.isFinite, profile.actorHeight > 0,
                  Double(clearance) * 2 < Double(spacing),
                  supports.treads.allSatisfy({ tread in
                      guard let tread else { return true }
                      return tread.floor.isFinite && tread.ceiling.isFinite && tread.floor < tread.ceiling
                  }) else { return nil }
        }
        func centres(_ base: Float, _ count: Int) -> [Float]? {
            var result = [Float]()
            for i in 0..<count {
                let value = base + Float(i) * spacing
                guard value.isFinite, result.last.map({ value > $0 }) ?? true else { return nil }
                if supports != nil, let last = result.last, Double(value) - Double(last) <= 2 * Double(clearance) {
                    return nil
                }
                result.append(value)
            }
            return result
        }
        guard let xs = centres(origin.x, width), let zs = centres(origin.y, height) else { return nil }
        let margin = Double(clearance)
        var open = Array(repeating: true, count: width * height)
        var edges = Array(repeating: UInt8(0), count: open.count)
        if let supports {
            for i in open.indices {
                guard let here = supports.treads[i], supports.permits(here, here) else {
                    open[i] = false
                    continue
                }
                if i % width + 1 < width, let next = supports.treads[i + 1], !supports.permits(here, next) {
                    edges[i] |= SectorWalkability.Side.highX.mask
                }
                if i + width < open.count, let next = supports.treads[i + width], !supports.permits(here, next) {
                    edges[i] |= SectorWalkability.Side.highZ.mask
                }
            }
        }
        for obstacle in obstacles {
            let x0 = Double(obstacle.lower.x) - margin, x1 = Double(obstacle.upper.x) + margin
            let z0 = Double(obstacle.lower.y) - margin, z1 = Double(obstacle.upper.y) + margin
            for z in zs.indices {
                let insideZ = Double(zs[z]) >= z0 && Double(zs[z]) <= z1
                // Continue the sweep one full step past each perimeter. Both
                // sides of a boundary test their own walls over the whole step.
                let nextZ = z + 1 < height ? Double(zs[z + 1]) : Double(zs[z]) + Double(spacing)
                let acrossZ = Double(zs[z]) <= z1 && nextZ >= z0
                let lowZ = z == 0 && Double(zs[z]) >= z0 && Double(zs[z]) - Double(spacing) <= z1
                if !insideZ && !acrossZ && !lowZ { continue }
                for x in xs.indices {
                    let i = z * width + x
                    let insideX = Double(xs[x]) >= x0 && Double(xs[x]) <= x1
                    if insideX && insideZ { open[i] = false }
                    if insideX && acrossZ { edges[i] |= SectorWalkability.Side.highZ.mask }
                    if insideX && lowZ { edges[i] |= SectorWalkability.Side.lowZ.mask }
                    guard insideZ else { continue }
                    let nextX = x + 1 < width ? Double(xs[x + 1]) : Double(xs[x]) + Double(spacing)
                    if Double(xs[x]) <= x1 && nextX >= x0 { edges[i] |= SectorWalkability.Side.highX.mask }
                    if x == 0 && Double(xs[x]) >= x0 && Double(xs[x]) - Double(spacing) <= x1 {
                        edges[i] |= SectorWalkability.Side.lowX.mask
                    }
                }
            }
        }
        self.init(revision: revision, width: width, height: height, walkable: open,
                  blockers: blockers, closedEdges: edges,
                  layout: Layout(origin: origin, spacing: spacing, clearance: clearance, supports: supports))
    }

}

/// A deterministic perception and attention primitive. The game supplies
/// stimuli, occlusion, scores and movement. Call once per simulation tick.
public struct NPCDecision: Sendable {
    public typealias Cell = SIMD2<Int>
    public enum Failure: Swift.Error, Equatable { case invalidInput, invalidUtility }
    public enum Sense: Sendable, Equatable { case sight, hearing }
    public struct Stimulus: Sendable {
        public let id: UInt64
        public let cell: Cell
        public let visible: Bool
        public let hearingRadius: Int
        public let strength: Double

        public init(id: UInt64, cell: Cell, visible: Bool, hearingRadius: Int, strength: Double) {
            self.id = id
            self.cell = cell
            self.visible = visible
            self.hearingRadius = hearingRadius
            self.strength = strength
        }
    }
    public struct Memory: Sendable, Equatable {
        public let id: UInt64
        public let cell: Cell
        public let sense: Sense
        public let observedAt: UInt64
        public let strength: Double

        public init(id: UInt64, cell: Cell, sense: Sense, observedAt: UInt64, strength: Double) {
            self.id = id
            self.cell = cell
            self.sense = sense
            self.observedAt = observedAt
            self.strength = strength
        }
    }

    /// Last observations in a game-defined local coordinate space. Never
    /// persist a path, search frontier, or a claim that the target still exists.
    public struct Knowledge: Sendable, Equatable {
        public let space: UInt64
        public let tick: UInt64
        public let capacity: Int
        public let memoryTicks: UInt64
        public let observations: [Memory]

        /// For bounded storage adapters. Require canonical ordering by stable ID.
        public init?(space: UInt64, tick: UInt64, capacity: Int, memoryTicks: UInt64,
                     observations: [Memory]) {
            guard NPCDecision.validRetention(capacity, memoryTicks), observations.count <= capacity else { return nil }
            var previous: UInt64?
            for item in observations {
                guard previous.map({ $0 < item.id }) ?? true, NPCDecision.valid(item.cell),
                      item.strength.isFinite, (0...1).contains(item.strength),
                      item.observedAt <= tick, tick - item.observedAt <= memoryTicks else { return nil }
                previous = item.id
            }
            self.space = space
            self.tick = tick
            self.capacity = capacity
            self.memoryTicks = memoryTicks
            // A regional save can retain hundreds of knowledge records while
            // a worker runs. Do not pin a caller's oversized scratch buffer.
            self.observations = observations.capacity > 64 ? observations.map { $0 } : observations
        }
    }
    public enum Route: Equatable, Sendable {
        case idle
        case path([Cell])
        case deferred
        case unreachable
        case unavailable
    }
    public struct Result: Sendable, Equatable {
        public let attention: Memory?
        public let route: Route
        public let sightChecks: Int
    }

    private let capacity: Int
    private let memoryTicks: UInt64
    private let sightRadius: Int
    private let sightCosine: Double
    private var memories: [UInt64: Memory] = [:]
    private var previousTick: UInt64?
    private var path: [Cell] = []
    private var routeGoal: Cell?
    private var routeRevision: UInt64?
    private var search: WalkabilityTile.Search?

    /// A recipe for replaying bounded work on the original grid. Bind this
    /// to the actor's knowledge in the same game-versioned checkpoint.
    public struct NavigationProgress: Sendable, Equatable {
        public let revision: UInt64
        public let start: Cell
        public let goal: Cell
        /// Nil means rebuild a completed route. A positive count requires
        /// exactly that many expansions and a still unfinished search.
        public let pendingExpansions: UInt?

        public init(revision: UInt64, start: Cell, goal: Cell, pendingExpansions: UInt?) {
            self.revision = revision
            self.start = start
            self.goal = goal
            self.pendingExpansions = pendingExpansions
        }
    }

    func navigationProgress(at tick: UInt64) throws -> NavigationProgress? {
        guard previousTick == tick else { throw Failure.invalidInput }
        guard let start = search?.start ?? path.first, let goal = routeGoal,
              let revision = routeRevision else { return nil }
        return NavigationProgress(revision: revision, start: start, goal: goal,
                                  pendingExpansions: search?.expansions)
    }

    mutating func rebuildNavigation(_ progress: NavigationProgress?, at tick: UInt64,
                                    grid: NPCNavigationGrid?, remaining: inout UInt) throws {
        guard previousTick == tick else { throw Failure.invalidInput }
        path = []
        routeGoal = nil
        routeRevision = nil
        search = nil
        guard let progress else { return }
        guard let grid, grid.revision == progress.revision,
              memories.values.contains(where: { $0.cell == progress.goal }) else {
            throw Failure.invalidInput
        }
        if let count = progress.pendingExpansions {
            guard count > 0, count < UInt(WalkabilityTile.maximumCellCount), count <= remaining
            else { throw Failure.invalidInput }
        }
        var replay = WalkabilityTile.Search(start: progress.start, goal: progress.goal)
        switch replay.advance(in: grid.tile, budget: progress.pendingExpansions ?? remaining) {
        case .path(let cells) where progress.pendingExpansions == nil:
            path = cells
        case .outOfBudget where progress.pendingExpansions == replay.expansions:
            search = replay
        default:
            throw Failure.invalidInput
        }
        remaining -= replay.expansions
        routeGoal = progress.goal
        routeRevision = progress.revision
    }

    private static func validRetention(_ capacity: Int, _ ticks: UInt64) -> Bool {
        (1...32).contains(capacity) && (1...36000).contains(ticks)
    }

    /// cosHalfFOV uses -1 for a full circle and 1 for directly ahead.
    public init?(memoryCapacity: Int, memoryTicks: UInt64, sightRadius: Int, cosHalfFOV: Double) {
        guard Self.validRetention(memoryCapacity, memoryTicks),
              (0...4096).contains(sightRadius), cosHalfFOV.isFinite,
              (-1...1).contains(cosHalfFOV) else { return nil }
        capacity = memoryCapacity
        self.memoryTicks = memoryTicks
        self.sightRadius = sightRadius
        sightCosine = cosHalfFOV
    }

    /// Capture after a successful decision. Change space when coordinates
    /// change meaning, even if a new grid happens to have the same dimensions.
    public func knowledge(in space: UInt64) -> Knowledge? {
        guard let tick = previousTick else { return nil }
        return Knowledge(space: space, tick: tick, capacity: capacity, memoryTicks: memoryTicks,
                         observations: memories.values.sorted { $0.id < $1.id })
    }

    /// Resume after the last fully simulated tick. Age observations across
    /// dormancy without learning about events that the actor did not perceive.
    public init?(resuming knowledge: Knowledge, in space: UInt64, through tick: UInt64,
                 sightRadius: Int, cosHalfFOV: Double) {
        guard knowledge.space == space, tick >= knowledge.tick else { return nil }
        self.init(memoryCapacity: knowledge.capacity, memoryTicks: knowledge.memoryTicks,
                  sightRadius: sightRadius, cosHalfFOV: cosHalfFOV)
        previousTick = tick
        for item in knowledge.observations where tick - item.observedAt <= memoryTicks {
            memories[item.id] = item
        }
    }

    /// Scores are in 0...1. An invalid score rejects the tick without changing
    /// state. The game owns callback side effects and must serialize calls.
    /// At most 64 stimuli and 64 sight checks are permitted per tick. A missing
    /// grid invalidates the route. A zero budget defers a required replan.
    /// Deferred searches retain their bounded frontier until the start, goal,
    /// or grid revision changes. Revisions must uniquely identify grid content.
    public mutating func advance(tick: UInt64, observer: Cell, facing: SIMD2<Double>,
        stimuli: [Stimulus], grid: NPCNavigationGrid?, routeExpansionBudget: UInt,
        hasLineOfSight: (Cell, Cell) -> Bool,
        utility: (Memory, UInt64) -> Double) throws -> Result {
        try measuredAdvance(tick: tick, observer: observer, facing: facing, stimuli: stimuli,
            grid: grid, routeExpansionBudget: routeExpansionBudget, hasLineOfSight: hasLineOfSight,
            utility: utility).result
    }

    // nil means no search was issued. A trivial or invalid route can cost
    // zero expansions while still consuming one search slot.
    mutating func measuredAdvance(tick: UInt64, observer: Cell, facing: SIMD2<Double>,
        stimuli: [Stimulus], grid: NPCNavigationGrid?, routeExpansionBudget: UInt,
        precheckReachability: Bool = false,
        hasLineOfSight: (Cell, Cell) -> Bool,
        utility: (Memory, UInt64) -> Double) throws -> (result: Result, expansions: UInt?) {
        let forwardLength = (facing.x * facing.x + facing.y * facing.y).squareRoot()
        guard Self.valid(observer), facing.x.isFinite, facing.y.isFinite,
              forwardLength.isFinite, forwardLength > 0.000001, stimuli.count <= 64,
              routeExpansionBudget <= 4096,
              previousTick.map({ tick > $0 }) ?? true,
              Set(stimuli.map(\.id)).count == stimuli.count,
              stimuli.allSatisfy({ Self.valid($0.cell) && (0...4096).contains($0.hearingRadius)
                  && $0.strength.isFinite && (0...1).contains($0.strength) }) else { throw Failure.invalidInput }

        var next = memories.filter { tick >= $0.value.observedAt && tick - $0.value.observedAt <= memoryTicks }
        var sightChecks = 0
        for item in stimuli.sorted(by: { $0.id < $1.id }) {
            let dx = Double(item.cell.x - observer.x), dy = Double(item.cell.y - observer.y)
            let distanceSquared = dx * dx + dy * dy
            let distance = distanceSquared.squareRoot()
            let dot = dx * facing.x + dy * facing.y
            // Avoid rounding outside [-1, 1] at the exact angular endpoints.
            let exactlyAligned: Bool
            if sightCosine == 1 {
                let left = dx * facing.y, right = dy * facing.x
                exactlyAligned = left == right &&
                    (-left).addingProduct(dx, facing.y) == (-right).addingProduct(dy, facing.x)
            } else { exactlyAligned = false }
            let insideFOV = distance == 0 || sightCosine == -1 ||
                (sightCosine == 1 ? dot > 0 && exactlyAligned
                                  : dot / (distance * forwardLength) >= sightCosine)
            var sight = false
            if item.visible && distanceSquared <= Double(sightRadius * sightRadius) && insideFOV {
                sightChecks += 1
                sight = hasLineOfSight(observer, item.cell)
            }
            let heard = item.hearingRadius > 0 && distanceSquared <= Double(item.hearingRadius * item.hearingRadius)
            guard sight || heard else { continue }
            let observation = Memory(id: item.id, cell: item.cell, sense: sight ? .sight : .hearing,
                                     observedAt: tick, strength: item.strength)
            if next[item.id] == nil && next.count == capacity {
                // Eviction is deterministic and never depends on Dictionary iteration order.
                let oldest = next.values.min {
                    $0.observedAt == $1.observedAt ? $0.id < $1.id : $0.observedAt < $1.observedAt
                }!
                next.removeValue(forKey: oldest.id)
            }
            next[item.id] = observation
        }
        var choice: Memory?
        var highest = 0.0
        var reachable: Memory?
        var reachableScore = 0.0
        let region = grid?.regions[observer]
        for candidate in next.values.sorted(by: { $0.id < $1.id }) {
            let score = utility(candidate, tick - candidate.observedAt)
            guard score.isFinite, (0...1).contains(score) else { throw Failure.invalidUtility }
            if score > highest { highest = score; choice = candidate }
            if let region, grid?.regions[candidate.cell] == region, score > reachableScore {
                reachable = candidate
                reachableScore = score
            }
        }

        // Keep the strongest observation for diagnostics when no goal is
        // reachable. Search at most one route, even with many observations.
        choice = reachable ?? choice
        var nextPath = path
        var nextGoal = routeGoal
        var nextRevision = routeRevision
        var nextSearch = search
        var expansions: UInt?
        let route: Route
        if let goal = choice?.cell, let grid {
            if nextGoal != goal || nextRevision != grid.revision {
                nextPath = []
                nextSearch = nil
            }
            if let index = nextPath.firstIndex(of: observer) { nextPath = Array(nextPath[index...]) }
            else { nextPath = [] }
            // Movement invalidates unfinished work even when this tick cannot search.
            if let pending = nextSearch, pending.start != observer { nextSearch = nil }
            if precheckReachability && reachable == nil {
                // Scoring already checked every candidate against the tile's
                // connected regions. Never retain a frontier from another start.
                nextPath = []
                nextSearch = nil
                route = .unreachable
            } else if !nextPath.isEmpty { route = .path(nextPath) }
            else if routeExpansionBudget == 0 { route = .deferred }
            else {
                if nextSearch?.start != observer || nextSearch?.goal != goal {
                    nextSearch = WalkabilityTile.Search(start: observer, goal: goal)
                }
                let before = nextSearch!.expansions
                let outcome = nextSearch!.advance(in: grid.tile, budget: routeExpansionBudget)
                expansions = nextSearch!.expansions - before
                switch outcome {
                case .path(let found): nextPath = found; nextSearch = nil; route = .path(found)
                case .outOfBudget: route = .deferred
                case .outsideTile, .unreachable: nextSearch = nil; route = .unreachable
                }
            }
            nextGoal = goal
            nextRevision = grid.revision
        } else {
            nextPath = []; nextGoal = nil; nextRevision = nil; nextSearch = nil
            route = choice == nil ? .idle : .unavailable
        }
        memories = next
        previousTick = tick
        path = nextPath
        routeGoal = nextGoal
        routeRevision = nextRevision
        search = nextSearch
        return (Result(attention: choice, route: route, sightChecks: sightChecks), expansions)
    }

    private static func valid(_ cell: Cell) -> Bool {
        (-1_000_000...1_000_000).contains(cell.x) && (-1_000_000...1_000_000).contains(cell.y)
    }
}
