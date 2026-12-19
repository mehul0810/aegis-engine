/// Admission and cell density for one active population window. The caller
/// supplies stable IDs and owns the corresponding simulation handles.
public struct PopulationRoster: Sendable {
    public struct Member: Equatable, Sendable {
        public let id: UInt64
        public let cell: UInt64

        public init(id: UInt64, cell: UInt64) {
            self.id = id
            self.cell = cell
        }
    }

    public enum Failure: Error, Equatable {
        case invalidLimits, invalidTick, changeLimit, invalidIdentity, capacity, density
    }

    private let capacity: Int
    private let maximumPerCell: Int
    private let maximumChanges: Int
    private var cells: [UInt64: UInt64] = [:]
    private var counts: [UInt64: Int] = [:]
    private var lastTick: UInt64?

    public init(capacity: Int, maximumPerCell: Int, maximumChanges: Int) throws {
        guard (1...4096).contains(capacity), (1...capacity).contains(maximumPerCell),
              (1...256).contains(maximumChanges) else { throw Failure.invalidLimits }
        self.capacity = capacity
        self.maximumPerCell = maximumPerCell
        self.maximumChanges = maximumChanges
    }

    /// Sorted inspection snapshot. Use the single-ID queries in hot loops.
    public var members: [Member] {
        cells.map { Member(id: $0.key, cell: $0.value) }.sorted { $0.id < $1.id }
    }

    public func count(in cell: UInt64) -> Int { counts[cell] ?? 0 }
    public func cell(of id: UInt64) -> UInt64? { cells[id] }

    /// One change per ID. Final densities allow simultaneous swaps at capacity.
    /// Validate the full batch before changing ownership or consuming the tick.
    public mutating func apply(tick: UInt64, spawning: [Member] = [], moving: [Member] = [],
                               despawning: [UInt64] = []) throws {
        if let lastTick, tick <= lastTick { throw Failure.invalidTick }
        guard spawning.count <= maximumChanges,
              moving.count <= maximumChanges - spawning.count,
              despawning.count <= maximumChanges - spawning.count - moving.count
        else { throw Failure.changeLimit }

        var changed = Set<UInt64>()
        var delta: [UInt64: Int] = [:]
        for id in despawning {
            guard let old = cells[id], changed.insert(id).inserted else { throw Failure.invalidIdentity }
            delta[old, default: 0] -= 1
        }
        for item in moving {
            guard let old = cells[item.id], old != item.cell, changed.insert(item.id).inserted
            else { throw Failure.invalidIdentity }
            delta[old, default: 0] -= 1
            delta[item.cell, default: 0] += 1
        }
        for item in spawning {
            guard cells[item.id] == nil, changed.insert(item.id).inserted else { throw Failure.invalidIdentity }
            delta[item.cell, default: 0] += 1
        }
        guard cells.count - despawning.count + spawning.count <= capacity else { throw Failure.capacity }
        for (cell, change) in delta where count(in: cell) + change > maximumPerCell {
            throw Failure.density
        }
        for (cell, change) in delta {
            let total = count(in: cell) + change
            counts[cell] = total == 0 ? nil : total
        }
        for id in despawning { cells[id] = nil }
        for item in moving { cells[item.id] = item.cell }
        for item in spawning { cells[item.id] = item.cell }
        lastTick = tick
    }
}
