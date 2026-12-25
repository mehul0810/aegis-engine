import Foundation
import simd

/// Immutable, bounded local-frame roster shared by pedestrian and vehicle
/// avoidance queries within a simulation tick. A single caller owns movement
/// integration, collisions and junction permits; decisions never mutate poses.
public struct TrafficNeighborhood: Sendable {
    public enum Failure: Error, Equatable { case invalidConfiguration, invalidActor, duplicateActor, rosterCapacity }
    public enum Decision: Equatable, Sendable {
        case avoidance(NPCLocalAvoidance.Result)
        /// No safe complete neighborhood was available. Stop/replan instead
        /// of issuing a velocity based on truncated nearby actors.
        case congested
    }

    private struct Cell: Hashable, Sendable {
        let x: Int
        let z: Int
        init(x: Int, z: Int) { self.x = x; self.z = z }
        init(_ point: SIMD2<Double>) {
            x = Int((point.x / 64).rounded(.down))
            z = Int((point.y / 64).rounded(.down))
        }
    }

    private let actors: [UInt64: NPCLocalAvoidance.Neighbor]
    private let buckets: [Cell: [NPCLocalAvoidance.Neighbor]]
    private let maximumSpeed: Double
    private let maximumRadius: Double
    private let inspectionLimit: Int
    public let count: Int

    /// All actors must share the same rebase origin. Positions, velocities
    /// and radii use the same limits as NPCLocalAvoidance. No world-area cap.
    public init(actors roster: [NPCLocalAvoidance.Neighbor], capacity: Int = 4096,
                inspectionLimit: Int = 512) throws {
        guard (1...4096).contains(capacity), (1...4096).contains(inspectionLimit)
        else { throw Failure.invalidConfiguration }
        guard roster.count <= capacity else { throw Failure.rosterCapacity }
        var byID: [UInt64: NPCLocalAvoidance.Neighbor] = [:]
        var cells: [Cell: [NPCLocalAvoidance.Neighbor]] = [:]
        var speed: Double = 0, radius: Double = 0
        for actor in roster {
            guard abs(actor.position.x) <= 1_000_000, abs(actor.position.y) <= 1_000_000,
                  abs(actor.velocity.x) <= 100, abs(actor.velocity.y) <= 100,
                  (0.01...10).contains(actor.radius) else { throw Failure.invalidActor }
            guard byID.updateValue(actor, forKey: actor.id) == nil else { throw Failure.duplicateActor }
            cells[Cell(actor.position), default: []].append(actor)
            speed = max(speed, simd_length(actor.velocity))
            radius = max(radius, actor.radius)
        }
        actors = byID
        buckets = cells
        maximumSpeed = speed
        maximumRadius = radius
        self.inspectionLimit = inspectionLimit
        count = roster.count
    }

    /// Conservative reach includes both actors' possible displacement plus
    /// their footprints. Query visits at most 729 fixed-size cells over the
    /// supported horizon and examines no more than inspectionLimit entries.
    /// The local avoidance primitive handles exact swept-disc candidate checks.
    public func choose(actor id: UInt64, preferred: SIMD2<Double>, maxSpeed: Double,
                       horizon: Double) throws -> Decision {
        guard let actor = actors[id], abs(preferred.x) <= 100, abs(preferred.y) <= 100,
              (0...20).contains(maxSpeed), (0.01...5).contains(horizon)
        else { throw Failure.invalidActor }
        let reach = (maximumSpeed + maxSpeed) * horizon + maximumRadius + actor.radius
        let lower = Cell(actor.position - SIMD2(repeating: reach))
        let upper = Cell(actor.position + SIMD2(repeating: reach))
        var neighbors: [NPCLocalAvoidance.Neighbor] = []
        neighbors.reserveCapacity(64)
        var examined = 0
        for z in lower.z...upper.z {
            for x in lower.x...upper.x {
                guard let bucket = buckets[Cell(x: x, z: z)] else { continue }
                for other in bucket {
                    guard examined < inspectionLimit else { return .congested }
                    examined += 1
                    guard other.id != id else { continue }
                    let offset = other.position - actor.position
                    let limit = (simd_length(other.velocity) + maxSpeed) * horizon
                        + other.radius + actor.radius
                    guard abs(offset.x) <= limit, abs(offset.y) <= limit else { continue }
                    guard neighbors.count < 64 else { return .congested }
                    neighbors.append(other)
                }
            }
        }
        return .avoidance(try NPCLocalAvoidance.choose(position: actor.position, preferred: preferred,
            radius: actor.radius, maxSpeed: maxSpeed, horizon: horizon, neighbors: neighbors))
    }
}
