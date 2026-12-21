/// In-memory reference tile. Version 1 stores one walkability flag per cell in
/// row-major order. Coordinates are tile-local; both axes start at zero.
package struct WalkabilityTile: Sendable {
    package typealias Cell = SIMD2<Int>
    static let maximumCellCount = 4_096

    private let width: Int
    private let height: Int
    private let walkable: [Bool]

    package init?(version: Int, width: Int, height: Int, walkable: [Bool]) {
        guard version == 1, width > 0, height > 0,
              width <= Self.maximumCellCount / height,
              walkable.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.walkable = walkable
    }

    package enum QueryResult: Equatable {
        case path([Cell])
        case outsideTile
        case unreachable
        case outOfBudget
    }

    private func contains(_ cell: Cell) -> Bool {
        (0..<width).contains(cell.x) && (0..<height).contains(cell.y)
    }

    private func isWalkable(_ cell: Cell) -> Bool {
        walkable[cell.y * width + cell.x]
    }

    /// Compute once per loaded grid. The same neighbors as route() determine
    /// whether two destinations are in the same connected region.
    func connectedRegions() -> [Cell: Int] {
        var regions = [Cell: Int]()
        var queue = [Cell]()
        for y in 0..<height {
            for x in 0..<width {
                let start = Cell(x, y)
                guard isWalkable(start), regions[start] == nil else { continue }
                let region = y * width + x
                regions[start] = region
                queue.removeAll(keepingCapacity: true)
                queue.append(start)
                var index = 0
                while index < queue.count {
                    let current = queue[index]
                    index += 1
                    for delta in Self.steps {
                        let cell = current &+ delta
                        guard contains(cell), isWalkable(cell), regions[cell] == nil else { continue }
                        regions[cell] = region
                        queue.append(cell)
                    }
                }
            }
        }
        return regions
    }

    // This order resolves ties between shortest paths.
    private static let steps: [Cell] = [[1, 0], [0, 1], [-1, 0], [0, -1]]

    /// Retains a bounded frontier across simulation ticks.
    struct Search: Sendable {
        let start: Cell
        let goal: Cell
        private var queue: [Cell]
        private var parent: [Cell: Cell]
        private var head = 0
        var expansions: UInt { UInt(head) }

        init(start: Cell, goal: Cell) {
            self.start = start
            self.goal = goal
            queue = [start]
            parent = [start: start]
        }

        mutating func advance(in tile: WalkabilityTile, budget: UInt) -> QueryResult {
            guard tile.contains(start), tile.contains(goal) else { return .outsideTile }
            guard tile.isWalkable(start), tile.isWalkable(goal) else { return .unreachable }
            if start == goal { return .path([start]) }
            var expanded: UInt = 0
            while head < queue.count && expanded < budget {
                let current = queue[head]
                head += 1
                expanded += 1
                for delta in WalkabilityTile.steps {
                    let next = current &+ delta
                    guard tile.contains(next), tile.isWalkable(next), parent[next] == nil else { continue }
                    parent[next] = current
                    if next == goal {
                        var result = [goal]
                        var cursor = goal
                        while cursor != start {
                            cursor = parent[cursor]!
                            result.append(cursor)
                        }
                        return .path(result.reversed())
                    }
                    queue.append(next)
                }
            }
            return head == queue.count ? .unreachable : .outOfBudget
        }
    }

    /// Returns both endpoints. Expanding a cell examines at most four neighbors.
    /// Endpoint checks and a zero-length route require no expansions. Queue and
    /// predecessor storage grow only as cells are discovered, once per cell.
    package func route(from start: Cell, to goal: Cell, maximumExpansions: UInt) -> QueryResult {
        guard contains(start), contains(goal) else { return .outsideTile }
        guard isWalkable(start), isWalkable(goal) else { return .unreachable }
        if start == goal { return .path([start]) }

        var queue = [start]
        var parent = [start: start]
        var head = 0
        while head < queue.count {
            guard UInt(head) < maximumExpansions else { return .outOfBudget }
            let cell = queue[head]
            head += 1
            for step in Self.steps {
                // Queued cells passed the tile bounds check; adding one is representable.
                let next = cell &+ step
                guard contains(next), isWalkable(next), parent[next] == nil else { continue }
                parent[next] = cell
                if next == goal {
                    var path = [goal]
                    var cursor = goal
                    while cursor != start {
                        // Every discovered non-start cell has one recorded predecessor.
                        cursor = parent[cursor]!
                        path.append(cursor)
                    }
                    return .path(path.reversed())
                }
                queue.append(next)
            }
        }
        return .unreachable
    }
}

/// V1 binds each authored portal to one walkable perimeter cell. The game
/// owns seam placement and geometry. Change generation whenever cells or
/// portals change. Origins are deliberately absent from cell coordinates.
public struct SectorWalkability: Sendable {
    public typealias Cell = SIMD2<Int>
    private let tile: WalkabilityTile
    private let portals: [WorldSectorSeam: Cell]
    private let regions: [Cell: Int]

    public init?(version: Int, width: Int, height: Int, walkable: [Bool],
                 portals: [WorldSectorSeam: Cell]) {
        guard portals.count <= WorldSectorManifest.maximumSeamsPerSector,
              let tile = WalkabilityTile(version: version, width: width, height: height, walkable: walkable)
        else { return nil }
        for cell in portals.values {
            guard (0..<width).contains(cell.x), (0..<height).contains(cell.y),
                  cell.x == 0 || cell.x == width - 1 || cell.y == 0 || cell.y == height - 1,
                  walkable[cell.y * width + cell.x] else { return nil }
        }
        self.tile = tile
        self.portals = portals
        regions = tile.connectedRegions()
    }

    public struct Sector: Equatable, Sendable {
        public let id: UInt64
        public let generationID: UInt64

        public init(id: UInt64, generationID: UInt64) {
            self.id = id
            self.generationID = generationID
        }

        fileprivate func resident<Render, Collision>(
            in window: WorldSectorWindow<UInt64, WorldSectorGeneration<Render, Collision, SectorWalkability>>
        ) -> WorldSectorGeneration<Render, Collision, SectorWalkability>? {
            guard let active = window.payload(for: id),
                  active.manifest.sectorID == id, active.manifest.generationID == generationID,
                  window.payload(for: id, generationID: generationID) != nil else { return nil }
            return active
        }
    }

    public struct Segment: Equatable, Sendable {
        public let sector: Sector
        public let cells: [Cell]
    }

    public enum Result: Equatable, Sendable {
        case path([Segment], expansions: UInt)
        case unavailable, invalidCorridor, unreachable, outOfBudget
    }

    /// Follow a caller-selected corridor with exactly one seam ID per crossing.
    /// At most 65 segments of 4096 cells each. Charge each portal crossing as
    /// one expansion in addition to local BFS work. No partial route escapes.
    /// Recheck segment generations against the active window before following
    /// a saved path. An ambiguous sector during replacement is unavailable.
    public static func route<Render, Collision>(
        in window: WorldSectorWindow<UInt64, WorldSectorGeneration<Render, Collision, Self>>,
        through sectors: [Sector], seamIDs: [UInt64], from start: Cell, to goal: Cell,
        maximumExpansions: UInt
    ) -> Result {
        guard sectors.count <= 65 else { return .outOfBudget }
        guard !sectors.isEmpty, seamIDs.count == sectors.count - 1 else { return .invalidCorridor }
        var segments = [Segment]()
        var entry = start
        var used: UInt = 0
        for (index, sector) in sectors.enumerated() {
            guard let active = sector.resident(in: window) else { return .unavailable }
            let grid = active.walkability.payload
            if index > 0 {
                let seam = WorldSectorSeam(id: seamIDs[index - 1], neighborSectorID: sectors[index - 1].id)
                guard active.manifest.hasSeam(seam),
                      let arrival = grid.portals[seam] else { return .invalidCorridor }
                entry = arrival
                guard used < maximumExpansions else { return .outOfBudget }
                used += 1
            }
            var exit = goal
            if index < seamIDs.count {
                let seam = WorldSectorSeam(id: seamIDs[index], neighborSectorID: sectors[index + 1].id)
                guard active.manifest.hasSeam(seam),
                      let departure = grid.portals[seam] else { return .invalidCorridor }
                exit = departure
            }
            var search = WalkabilityTile.Search(start: entry, goal: exit)
            switch search.advance(in: grid.tile, budget: maximumExpansions - used) {
            case .path(let cells):
                used += search.expansions
                segments.append(Segment(sector: sector, cells: cells))
            case .outsideTile: return .invalidCorridor
            case .unreachable: return .unreachable
            case .outOfBudget: return .outOfBudget
            }
        }
        return .path(segments, expansions: used)
    }
}

extension SectorWalkability {
    /// Extract during loading or cooking. Keep only portal connectivity and
    /// selected endpoint cells, never the tile or its render/collision payload.
    public struct Summary: Sendable {
        public let sector: Sector
        fileprivate let links: [WorldSectorSeam: Int]
        fileprivate let endpoints: [Cell: Int]

        public init?<Render, Collision>(_ generation: WorldSectorGeneration<Render, Collision, SectorWalkability>,
                                       endpoints: [Cell] = []) {
            guard endpoints.count <= 64 else { return nil }
            let grid = generation.walkability.payload
            var selected: [Cell: Int] = [:]
            for cell in endpoints {
                guard let region = grid.regions[cell], selected[cell] == nil else { return nil }
                selected[cell] = region
            }
            var links: [WorldSectorSeam: Int] = [:]
            for seam in generation.manifest.seams {
                if let cell = grid.portals[seam] { links[seam] = grid.regions[cell] }
            }
            sector = Sector(id: generation.manifest.sectorID, generationID: generation.manifest.generationID)
            self.links = links
            self.endpoints = selected
        }
    }

    public enum Plan: Equatable, Sendable {
        case corridor(Corridor)
        case unavailable, unreachable, outOfBudget
    }

    /// A request itinerary only. Resolve each leg against the current window
    /// before motion. Do not retain permission to cross after a window change.
    public struct Corridor: Equatable, Sendable {
        public let sectors: [Sector]
        public let seamIDs: [UInt64]
        public let start: Cell
        public let goal: Cell

        /// One actor's confirmed progress. Keep the window stable during each
        /// call. Changed content must have a new generation. Replan on deviation.
        public struct Traversal: Sendable {
            public enum Step: Equatable, Sendable {
                case moved(expansions: UInt), waiting(expansions: UInt)
                case arrived, unavailable, invalidCorridor, unreachable, outOfBudget
            }

            public let corridor: Corridor
            public private(set) var index = 0
            public private(set) var cell: Cell
            public var sector: Sector { corridor.sectors[index] }
            public var isAtGoal: Bool { index == corridor.seamIDs.count && cell == corridor.goal }
            private var remaining: ArraySlice<Cell> = []
            private var arrival: Cell?

            public init(_ corridor: Corridor) {
                self.corridor = corridor
                cell = corridor.start
            }

            /// Offer one cell from a live leg. Confirm only actual arrival.
            /// Returning false retains the same waypoint. A throw cannot undo
            /// external effects. Cached steps spend no new search expansions.
            public mutating func advance<Render, Collision>(
                in window: WorldSectorWindow<UInt64, WorldSectorGeneration<Render, Collision, SectorWalkability>>,
                from current: Sector, cell actual: Cell, maximumExpansions: UInt,
                confirming confirm: (Sector, Cell) throws -> Bool
            ) rethrows -> Step {
                guard current == sector, actual == cell else { return .invalidCorridor }
                guard sector.resident(in: window) != nil else { return .unavailable }
                if isAtGoal { return .arrived }
                let next = index + 1
                if next < corridor.sectors.count, corridor.sectors[next].resident(in: window) == nil {
                    return .unavailable
                }
                var cost: UInt = 0
                if remaining.isEmpty && arrival == nil {
                    switch corridor.leg(in: window, at: index, from: current, cell: actual,
                                        maximumExpansions: maximumExpansions) {
                    case .path(let segments, let expansions):
                        remaining = segments[0].cells.dropFirst()
                        if segments.count == 2 { arrival = segments[1].cells.first }
                        cost = expansions
                    case .unavailable: return .unavailable
                    case .invalidCorridor: return .invalidCorridor
                    case .unreachable: return .unreachable
                    case .outOfBudget: return .outOfBudget
                    }
                }
                let crossing = remaining.isEmpty
                guard let target = remaining.first ?? arrival else { return .invalidCorridor }
                let destination = crossing ? corridor.sectors[next] : sector
                guard try confirm(destination, target) else { return .waiting(expansions: cost) }
                if crossing {
                    index = next
                    arrival = nil
                } else {
                    remaining = remaining.dropFirst()
                }
                cell = target
                return .moved(expansions: cost)
            }
        }

        /// One leg per sector. Cross to the next arrival cell, or finish
        /// within the destination. Advance index only after actual arrival.
        public func leg<Render, Collision>(
            in window: WorldSectorWindow<UInt64, WorldSectorGeneration<Render, Collision, SectorWalkability>>,
            at index: Int, from sector: Sector, cell: Cell, maximumExpansions: UInt
        ) -> Result {
            guard sectors.indices.contains(index), sectors[index] == sector else { return .invalidCorridor }
            func portal(_ current: Sector, _ neighbor: Sector, _ seam: UInt64) -> Cell? {
                guard let active = current.resident(in: window) else { return nil }
                let link = WorldSectorSeam(id: seam, neighborSectorID: neighbor.id)
                guard active.manifest.hasSeam(link) else { return nil }
                return active.walkability.payload.portals[link]
            }
            if index == 0 {
                guard cell == start else { return .invalidCorridor }
            } else {
                guard let entry = portal(sector, sectors[index - 1], seamIDs[index - 1]) else { return .unavailable }
                guard entry == cell else { return .invalidCorridor }
            }
            if index == seamIDs.count {
                return SectorWalkability.route(in: window, through: [sector], seamIDs: [],
                                               from: cell, to: goal, maximumExpansions: maximumExpansions)
            }
            let next = sectors[index + 1], seam = seamIDs[index]
            guard let arrival = portal(next, sector, seam) else { return .unavailable }
            return SectorWalkability.route(in: window, through: [sector, next], seamIDs: [seam],
                                           from: cell, to: arrival, maximumExpansions: maximumExpansions)
        }
    }

    /// Plan across a bounded set of summaries even when tiles are not loaded.
    /// Missing endpoints or ambiguous generations cannot authorize a corridor.
    public static func plan(in summaries: [Summary], from source: Sector, cell start: Cell,
                            to destination: Sector, cell goal: Cell, maximumRegions: Int) -> Plan {
        guard summaries.count <= 256, (1...256).contains(maximumRegions) else { return .outOfBudget }
        var index: [UInt64: Summary] = [:]
        for summary in summaries {
            guard index.updateValue(summary, forKey: summary.sector.id) == nil else { return .unavailable }
        }
        guard let first = index[source.id], first.sector == source, let initial = first.endpoints[start],
              let last = index[destination.id], last.sector == destination, let target = last.endpoints[goal]
        else { return .unavailable }
        return search(from: source, start: start, initial: initial, to: destination, goal: goal,
                      target: target, maximumRegions: maximumRegions, lookup: { index[$0] },
                      identity: { $0.sector }, seams: { Array($0.links.keys) }, component: { $0.links[$1] })
    }

    private struct Region: Hashable {
        let sector: UInt64
        let component: Int
    }

    /// Find a minimum-crossing corridor in the currently resident window, then run
    /// the existing bounded local searches. Each high-level expansion scans at most
    /// 64 authored seams. Disconnected areas of a single sector are distinct nodes.
    public static func discover<Render, Collision>(
        in window: WorldSectorWindow<UInt64, WorldSectorGeneration<Render, Collision, Self>>,
        from source: Sector, cell start: Cell, to destination: Sector, cell goal: Cell,
        maximumRegions: Int, maximumExpansions: UInt
    ) -> Result {
        typealias Generation = WorldSectorGeneration<Render, Collision, Self>
        guard (1...256).contains(maximumRegions) else { return .outOfBudget }
        func resident(_ id: UInt64) -> Generation? {
            guard let value = window.payload(for: id), value.manifest.sectorID == id,
                  window.payload(for: id, generationID: value.manifest.generationID) != nil else { return nil }
            return value
        }
        guard let first = resident(source.id), first.manifest.generationID == source.generationID,
              let last = resident(destination.id), last.manifest.generationID == destination.generationID
        else { return .unavailable }
        guard let initial = first.walkability.payload.regions[start],
              let target = last.walkability.payload.regions[goal] else { return .unreachable }
        let result = search(from: source, start: start, initial: initial, to: destination, goal: goal,
                            target: target, maximumRegions: maximumRegions, lookup: resident,
                            identity: { Sector(id: $0.manifest.sectorID, generationID: $0.manifest.generationID) },
                            seams: { $0.manifest.seams }, component: { active, seam in
            let grid = active.walkability.payload
            guard active.manifest.hasSeam(seam), let cell = grid.portals[seam] else { return nil }
            return grid.regions[cell]
        })
        switch result {
        case .unavailable: return .unavailable
        case .unreachable: return .unreachable
        case .outOfBudget: return .outOfBudget
        case .corridor(let path):
            return route(in: window, through: path.sectors, seamIDs: path.seamIDs,
                         from: start, to: goal, maximumExpansions: maximumExpansions)
        }
    }

    private static func search<Node>(
        from source: Sector, start: Cell, initial: Int, to destination: Sector, goal: Cell,
        target: Int, maximumRegions: Int, lookup: (UInt64) -> Node?, identity: (Node) -> Sector,
        seams: (Node) -> [WorldSectorSeam], component: (Node, WorldSectorSeam) -> Int?
    ) -> Plan {
        let root = Region(sector: source.id, component: initial)
        let end = Region(sector: destination.id, component: target)
        var queue = [root]
        var parent: [Region: (Region, UInt64)] = [:]
        var index = 0
        var incomplete = false
        while index < queue.count {
            let node = queue[index]
            index += 1
            if node == end {
                var current = end
                var sectors = [destination]
                var seams = [UInt64]()
                while let (prior, seam) = parent[current] {
                    guard sectors.count < 65 else { return .outOfBudget }
                    guard let previous = lookup(prior.sector) else { return .unavailable }
                    sectors.append(identity(previous))
                    seams.append(seam)
                    current = prior
                }
                return .corridor(Corridor(sectors: sectors.reversed(), seamIDs: seams.reversed(),
                                          start: start, goal: goal))
            }
            guard let active = lookup(node.sector) else { return .unavailable }
            let ordered = seams(active).sorted { ($0.neighborSectorID, $0.id) < ($1.neighborSectorID, $1.id) }
            for seam in ordered {
                guard component(active, seam) == node.component else { continue }
                guard let neighbor = lookup(seam.neighborSectorID) else {
                    incomplete = true
                    continue
                }
                let reverse = WorldSectorSeam(id: seam.id, neighborSectorID: node.sector)
                guard let component = component(neighbor, reverse) else { continue }
                let next = Region(sector: seam.neighborSectorID, component: component)
                if next == root || parent[next] != nil { continue }
                guard queue.count < maximumRegions else { return .outOfBudget }
                parent[next] = (node, seam.id)
                queue.append(next)
                if next == end {
                    index = queue.count - 1
                    break
                }
            }
        }
        return incomplete ? .unavailable : .unreachable
    }
}
