import Foundation
import simd

/// Pure-Core bounded multi-sector navigation mesh supporting A* polygon routing,
/// dynamic obstacle blocking, and cross-sector portal transitions.
public struct NavigationMesh: Sendable {
    public struct SectorID: RawRepresentable, Hashable, Sendable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
    }

    public struct NodeID: Hashable, Sendable {
        public let sector: SectorID
        public let localIndex: UInt32

        public init(sector: SectorID, localIndex: UInt32) {
            self.sector = sector
            self.localIndex = localIndex
        }
    }

    public struct NavNode: Equatable, Sendable {
        public let id: NodeID
        public let center: SIMD3<Float>
        public let radiusMeters: Float
        public var neighbors: [NodeID]

        public init(id: NodeID, center: SIMD3<Float>, radiusMeters: Float, neighbors: [NodeID] = []) {
            self.id = id
            self.center = center
            self.radiusMeters = max(radiusMeters, 0.1)
            self.neighbors = neighbors
        }
    }

    public static let maximumNodes = 16_384
    public static let maximumExpansions = 4_096

    private var nodes: [NodeID: NavNode] = [:]
    private var blockedNodes: Set<NodeID> = []

    public var nodeCount: Int { nodes.count }

    public init() {}

    @discardableResult
    public mutating func addNode(_ node: NavNode) -> Bool {
        guard nodes.count < Self.maximumNodes,
              node.center.x.isFinite, node.center.y.isFinite, node.center.z.isFinite else { return false }
        nodes[node.id] = node
        return true
    }

    /// Connects two nodes bidirectionally (works both within a sector and across sector portals).
    @discardableResult
    public mutating func connect(_ a: NodeID, _ b: NodeID) -> Bool {
        guard nodes[a] != nil, nodes[b] != nil, a != b else { return false }
        if !nodes[a]!.neighbors.contains(b) { nodes[a]!.neighbors.append(b) }
        if !nodes[b]!.neighbors.contains(a) { nodes[b]!.neighbors.append(a) }
        return true
    }

    public mutating func setBlocked(_ id: NodeID, _ blocked: Bool) {
        if blocked {
            blockedNodes.insert(id)
        } else {
            blockedNodes.remove(id)
        }
    }

    public func isBlocked(_ id: NodeID) -> Bool {
        blockedNodes.contains(id)
    }

    /// Bounded A* path query across sectors, respecting dynamically blocked nodes.
    public func findPath(from start: NodeID, to goal: NodeID,
                         expansionBudget: Int = maximumExpansions) -> [NodeID]? {
        guard let goalNode = nodes[goal], nodes[start] != nil,
              !blockedNodes.contains(start), !blockedNodes.contains(goal),
              expansionBudget > 0 else { return nil }
        if start == goal { return [start] }

        var open: Set<NodeID> = [start]
        var cameFrom: [NodeID: NodeID] = [:]
        var gScore: [NodeID: Float] = [start: 0]
        var fScore: [NodeID: Float] = [start: simd_distance(nodes[start]!.center, goalNode.center)]
        var expansions = 0

        while !open.isEmpty && expansions < expansionBudget {
            guard let current = open.min(by: { fScore[$0, default: .infinity] < fScore[$1, default: .infinity] }) else {
                break
            }
            if current == goal {
                var path: [NodeID] = [current]
                var cursor = current
                while let prev = cameFrom[cursor] {
                    path.append(prev)
                    cursor = prev
                }
                return path.reversed()
            }
            open.remove(current)
            expansions += 1

            let currentG = gScore[current, default: .infinity]
            guard let currentNode = nodes[current] else { continue }
            for neighbor in currentNode.neighbors {
                if blockedNodes.contains(neighbor) { continue }
                guard let neighborNode = nodes[neighbor] else { continue }
                let tentative = currentG + simd_distance(currentNode.center, neighborNode.center)
                if tentative < gScore[neighbor, default: .infinity] {
                    cameFrom[neighbor] = current
                    gScore[neighbor] = tentative
                    fScore[neighbor] = tentative + simd_distance(neighborNode.center, goalNode.center)
                    open.insert(neighbor)
                }
            }
        }
        return nil
    }
}
