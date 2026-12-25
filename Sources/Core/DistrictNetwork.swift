/// Directed links in one active simulation window. IDs are caller-owned;
/// this budget does not constrain the extent of the world.
public struct DistrictNetwork: Sendable {
    public struct Link: Hashable, Sendable {
        public let from, to: UInt64
        public init(_ from: UInt64, _ to: UInt64) {
            self.from = from
            self.to = to
        }
    }

    public enum Failure: Error, Equatable { case invalidTopology, invalidQuery, exhausted }
    private let edges: [UInt64: [UInt64]]
    private let links: Set<Link>

    public init(nodes: [UInt64], links: [Link]) throws {
        guard (1...512).contains(nodes.count), links.count <= 2048,
              Set(nodes).count == nodes.count, Set(links).count == links.count
        else { throw Failure.invalidTopology }
        var edges = Dictionary(uniqueKeysWithValues: nodes.map { ($0, [UInt64]()) })
        for link in links {
            guard link.from != link.to, edges[link.from] != nil, edges[link.to] != nil
            else { throw Failure.invalidTopology }
            edges[link.from]?.append(link.to)
        }
        self.edges = edges.mapValues { $0.sorted() }
        self.links = Set(links)
    }

    /// Fewest hops, ties resolved by stable ID at each fork. A missing path
    /// is distinct from insufficient search budget. No stale route cache.
    public func route(from: UInt64, to: UInt64, closed: Set<Link> = [],
                      maximumVisits: Int) throws -> [UInt64]? {
        guard edges[from] != nil, edges[to] != nil, (1...512).contains(maximumVisits),
              closed.count <= links.count, closed.isSubset(of: links) else { throw Failure.invalidQuery }
        var pending = [from]
        var predecessor = [from: from]
        var cursor = 0
        while cursor < pending.count {
            guard cursor < maximumVisits else { throw Failure.exhausted }
            let node = pending[cursor]
            cursor += 1
            if node == to {
                var path = [node]
                var current = node
                while current != from, let parent = predecessor[current] {
                    path.append(parent)
                    current = parent
                }
                return path.reversed()
            }
            for next in edges[node] ?? [] where predecessor[next] == nil && !closed.contains(Link(node, next)) {
                predecessor[next] = node
                pending.append(next)
            }
        }
        return nil
    }
}

extension SimulationRelevance {
    /// Extra detail only. Never defer collision, authoritative events or ownership transfers.
    /// Absolute elapsed ticks survive tier changes without resetting a countdown.
    public func detailInterval(near: Double, regional: Double, regionalInterval: UInt64,
                               distantInterval: UInt64) throws -> UInt64 {
        guard near.isFinite, near >= 0, regional.isFinite, regional > near,
              distance.isFinite, distance >= 0, predictedDistance.isFinite, predictedDistance >= 0,
              regionalInterval > 0, distantInterval >= regionalInterval else { throw Failure.invalidObservation }
        let closest = min(distance, predictedDistance)
        if critical || visible || closest <= near { return 1 }
        return closest <= regional ? regionalInterval : distantInterval
    }
}
