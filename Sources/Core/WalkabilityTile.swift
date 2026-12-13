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
