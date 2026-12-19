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
            guard let active = window.payload(for: sector.id),
                  window.payload(for: sector.id, generationID: sector.generationID) != nil,
                  active.manifest.sectorID == sector.id,
                  active.manifest.generationID == sector.generationID else { return .unavailable }
            let grid = active.walkability.payload
            if index > 0 {
                let seam = WorldSectorSeam(id: seamIDs[index - 1], neighborSectorID: sectors[index - 1].id)
                guard active.manifest.seams.contains(seam),
                      let arrival = grid.portals[seam] else { return .invalidCorridor }
                entry = arrival
                guard used < maximumExpansions else { return .outOfBudget }
                used += 1
            }
            var exit = goal
            if index < seamIDs.count {
                let seam = WorldSectorSeam(id: seamIDs[index], neighborSectorID: sectors[index + 1].id)
                guard active.manifest.seams.contains(seam),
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
                    guard let previous = resident(prior.sector) else { return .unavailable }
                    sectors.append(.init(id: prior.sector, generationID: previous.manifest.generationID))
                    seams.append(seam)
                    current = prior
                }
                return route(in: window, through: sectors.reversed(), seamIDs: seams.reversed(),
                             from: start, to: goal, maximumExpansions: maximumExpansions)
            }
            guard let active = resident(node.sector) else { return .unavailable }
            let grid = active.walkability.payload
            let ordered = active.manifest.seams.sorted { ($0.neighborSectorID, $0.id) < ($1.neighborSectorID, $1.id) }
            for seam in ordered {
                guard let exit = grid.portals[seam], grid.regions[exit] == node.component else { continue }
                guard let neighbor = resident(seam.neighborSectorID) else {
                    incomplete = true
                    continue
                }
                let reverse = WorldSectorSeam(id: seam.id, neighborSectorID: node.sector)
                let arrival = neighbor.walkability.payload
                guard neighbor.manifest.seams.contains(reverse), let entry = arrival.portals[reverse],
                      let component = arrival.regions[entry] else { continue }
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
