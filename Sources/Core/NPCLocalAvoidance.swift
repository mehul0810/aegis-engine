import Foundation
import simd

/// Chooses a constant horizontal velocity against caller-supplied moving discs.
/// Consumers update the neighborhood each tick and still own collision response,
/// navigation boundaries and ordering of agents on their simulation executor.
public enum NPCLocalAvoidance {
    public struct Neighbor: Sendable {
        public let id: UInt64
        public let position: SIMD2<Double>
        public let velocity: SIMD2<Double>
        public let radius: Double
        public init(id: UInt64, position: SIMD2<Double>, velocity: SIMD2<Double>, radius: Double) {
            self.id = id
            self.position = position
            self.velocity = velocity
            self.radius = radius
        }
    }
    public enum Result: Equatable, Sendable {
        case velocity(SIMD2<Double>)
        /// No candidate is safe over the horizon. The consumer must stop and
        /// resolve the blocked condition rather than execute an unsafe velocity.
        case blocked
        /// Already intersecting. The consumer must use collision resolution.
        case overlapping
    }
    public enum Failure: Error, Equatable { case invalidInput }

    /// Scores a fixed set of 18 bounded candidates. It tests closest approach
    /// continuously during the horizon for every supplied neighbor. Fixed
    /// ordering and ID sorting make the result independent of neighbor ordering.
    public static func choose(position: SIMD2<Double>, preferred: SIMD2<Double>, radius: Double,
                              maxSpeed: Double, horizon: Double, neighbors: [Neighbor]) throws -> Result {
        func valid(_ vector: SIMD2<Double>, limit: Double) -> Bool {
            vector.x.isFinite && vector.y.isFinite && abs(vector.x) <= limit && abs(vector.y) <= limit
        }
        guard valid(position, limit: 1_000_000), valid(preferred, limit: 100),
              radius.isFinite, (0.01...10).contains(radius), maxSpeed.isFinite, (0...20).contains(maxSpeed),
              horizon.isFinite, (0.01...5).contains(horizon), neighbors.count <= 64,
              Set(neighbors.map(\.id)).count == neighbors.count,
              neighbors.allSatisfy({ valid($0.position, limit: 1_000_000) && valid($0.velocity, limit: 100)
                  && $0.radius.isFinite && (0.01...10).contains($0.radius) }) else { throw Failure.invalidInput }
        let ordered = neighbors.sorted { $0.id < $1.id }
        for other in ordered {
            let offset = other.position - position
            if simd_length_squared(offset) < pow(radius + other.radius, 2) { return .overlapping }
        }
        let length = simd_length(preferred)
        let wanted = length > maxSpeed && length > 0 ? preferred * (maxSpeed / length) : preferred
        var candidates = [wanted, SIMD2<Double>.zero]
        // Half and full speed samples provide passing options and slowing down.
        for speed in [0.5, 1.0] {
            for index in 0..<8 {
                let angle = Double(index) * .pi / 4
                candidates.append(SIMD2(cos(angle), sin(angle)) * (maxSpeed * speed))
            }
        }
        var best: SIMD2<Double>?
        var bestError = Double.infinity
        for candidate in candidates {
            var safe = true
            for other in ordered {
                let offset = other.position - position
                let relative = other.velocity - candidate
                let relativeSquared = simd_length_squared(relative)
                let time = relativeSquared > 1e-12 ? min(horizon, max(0, -simd_dot(offset, relative) / relativeSquared)) : 0
                let closest = offset + relative * time
                let clearance = radius + other.radius
                if simd_length_squared(closest) < clearance * clearance {
                    safe = false
                    break
                }
            }
            if safe {
                let error = simd_length_squared(candidate - wanted)
                if error < bestError { best = candidate; bestError = error }
            }
        }
        return best.map(Result.velocity) ?? .blocked
    }
}
