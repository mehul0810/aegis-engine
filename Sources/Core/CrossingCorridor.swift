/// A shared longitudinal road coordinate for adjacent local physics zones.
/// Each crossing uses the same pre-step vehicle snapshot. Distances are metres.
public struct CrossingCorridor: Sendable {
    public enum Failure: Error { case invalid }
    public struct Zone: Sendable {
        public let lower, upper: Double
        public init(lower: Double, upper: Double) { self.lower = lower; self.upper = upper }
    }
    private let zones: [Zone]
    private let clearance: Double
    public init(zones: [Zone], clearance: Double) throws {
        guard (1...64).contains(zones.count), clearance.isFinite, clearance > 0,
              zones.allSatisfy({ $0.lower.isFinite && $0.upper.isFinite && $0.lower < $0.upper &&
                  ($0.lower - clearance).isFinite && ($0.upper + clearance).isFinite }),
              zip(zones, zones.dropFirst()).allSatisfy({ $0.upper + clearance < $1.lower - clearance })
        else { throw Failure.invalid }
        self.zones = zones
        self.clearance = clearance
    }
    public struct Plan: Equatable, Sendable {
        public let pedestriansMayEnter: [Bool]
        public let travelLimits: [Double]
    }

    /// Vehicles already committed to a zone must drain. Each follower may
    /// travel only to the preceding vehicle's old rear clearance boundary.
    public func plan(frontToBack positions: [Double], demand: [Bool], occupied: [Bool],
                     spacing: Double, maximumTravel: Double) throws -> Plan {
        guard positions.count <= 256, demand.count == zones.count, occupied.count == zones.count,
              positions.allSatisfy(\.isFinite), spacing.isFinite, spacing > 0,
              maximumTravel.isFinite, maximumTravel >= 0,
              zip(positions, positions.dropFirst()).allSatisfy({ $0 - $1 >= spacing })
        else { throw Failure.invalid }
        var limits = [Double](repeating: maximumTravel, count: positions.count)
        for i in positions.indices where i > 0 {
            limits[i] = min(limits[i], positions[i-1] - positions[i] - spacing)
        }
        var entry = [Bool](repeating: false, count: zones.count)
        for i in zones.indices where demand[i] || occupied[i] {
            let stop = zones[i].lower - clearance
            let exit = zones[i].upper + clearance
            var clear = true
            for j in positions.indices {
                if positions[j] <= stop {
                    limits[j] = min(limits[j], stop - positions[j])
                } else if positions[j] < exit {
                    guard !occupied[i] else { throw Failure.invalid }
                    clear = false
                }
            }
            entry[i] = clear
        }
        return Plan(pedestriansMayEnter: entry, travelLimits: limits)
    }
}
