import Foundation

/// Pure-Core deterministic road-lane graph, coordinated traffic signals,
/// and Intelligent Driver Model (IDM) car-following / braking simulation.
public struct TrafficNetwork: Sendable {
    public enum SignalPhase: Equatable, Sendable {
        case green
        case yellow
        case red
    }

    public struct IntersectionSignal: Equatable, Sendable {
        public let greenDuration: Double
        public let yellowDuration: Double
        public let redDuration: Double
        public let pedestrianPhaseDuration: Double
        public private(set) var elapsed: Double = 0

        public var cycleDuration: Double {
            greenDuration + yellowDuration + redDuration + pedestrianPhaseDuration
        }

        public init?(greenDuration: Double = 18, yellowDuration: Double = 3,
                     redDuration: Double = 18, pedestrianPhaseDuration: Double = 8) {
            let total = greenDuration + yellowDuration + redDuration + pedestrianPhaseDuration
            guard greenDuration.isFinite, yellowDuration.isFinite, redDuration.isFinite,
                  pedestrianPhaseDuration.isFinite, greenDuration > 0, yellowDuration > 0,
                  redDuration > 0, pedestrianPhaseDuration >= 0, total.isFinite else { return nil }
            self.greenDuration = greenDuration
            self.yellowDuration = yellowDuration
            self.redDuration = redDuration
            self.pedestrianPhaseDuration = pedestrianPhaseDuration
        }

        public mutating func advance(_ dt: Double) {
            guard dt.isFinite, dt >= 0 else { return }
            let cycle = cycleDuration
            let remainder = dt.truncatingRemainder(dividingBy: cycle)
            let untilWrap = cycle - elapsed
            let next = remainder >= untilWrap ? remainder - untilWrap : elapsed + remainder
            elapsed = next >= cycle ? 0 : next
        }

        public var vehiclePhase: SignalPhase {
            if elapsed < greenDuration { return .green }
            if elapsed < greenDuration + yellowDuration { return .yellow }
            return .red
        }

        public var pedestriansMayCross: Bool {
            elapsed >= greenDuration + yellowDuration + redDuration
        }
    }

    public struct VehicleState: Equatable, Sendable {
        public let id: UInt64
        public var laneID: UInt32
        public var positionMeters: Double
        public var speedMPS: Double
        public var desiredSpeedMPS: Double

        public init(id: UInt64, laneID: UInt32, positionMeters: Double,
                    speedMPS: Double, desiredSpeedMPS: Double = 13.9) {
            self.id = id
            self.laneID = laneID
            self.positionMeters = positionMeters
            self.speedMPS = max(speedMPS, 0)
            self.desiredSpeedMPS = max(desiredSpeedMPS, 0.1)
        }
    }

    /// Intelligent Driver Model longitudinal acceleration (m/s²).
    /// Produces smooth braking approaching a stopped vehicle or red signal without collisions.
    public static func idmAcceleration(speed: Double,
                                       desiredSpeed: Double,
                                       gapMeters: Double?,
                                       leadSpeed: Double?,
                                       maxAccel: Double = 2.2,
                                       comfortDecel: Double = 3.0,
                                       minGap: Double = 2.0,
                                       headwaySeconds: Double = 1.5) -> Double {
        guard speed.isFinite, desiredSpeed.isFinite, maxAccel.isFinite, comfortDecel.isFinite,
              minGap.isFinite, headwaySeconds.isFinite,
              gapMeters.map({ $0.isFinite }) ?? true, leadSpeed.map({ $0.isFinite }) ?? true,
              maxAccel > 0, comfortDecel > 0, minGap >= 0, headwaySeconds >= 0 else { return 0 }
        let v = max(speed, 0)
        let v0 = max(desiredSpeed, 0.1)
        let freeTerm = 1.0 - pow(v / v0, 4.0)
        guard let gap = gapMeters else {
            return max(-9, min(maxAccel, maxAccel * freeTerm))
        }
        let s = max(gap, 0.05)
        let deltaV = v - (leadSpeed ?? 0)
        let sStar = minGap + max(0.0, v * headwaySeconds + (v * deltaV) / (2.0 * sqrt(maxAccel * comfortDecel)))
        let interaction = pow(sStar / s, 2.0)
        let acceleration = maxAccel * (freeTerm - interaction)
        return acceleration.isNaN ? -9 : max(-9.0, min(maxAccel, acceleration))
    }

    /// Source-compatible wrapper. A rejected lane update leaves the array
    /// unchanged. Use stepLaneChecked to distinguish refusal from success.
    public static func stepLane(_ vehicles: inout [VehicleState],
                                dt: Double,
                                redStopPositionMeters: Double? = nil) {
        _ = stepLaneChecked(&vehicles, dt: dt, redStopPositionMeters: redStopPositionMeters)
    }

    public static let maximumLaneVehicles = 4096

    /// Conservative one-tick kinematic lane update for a fictional game.
    /// Accepts a coherent single-lane roster with an authored stop coordinate;
    /// invalid, overlapping or excessive input is refused atomically. The
    /// authored fixed vehicle length remains 4.5 m, matching the existing IDM.
    /// Collision physics, junction admission and lane changes are separate owners.
    @discardableResult
    public static func stepLaneChecked(_ vehicles: inout [VehicleState], dt: Double,
                                       redStopPositionMeters: Double? = nil) -> Bool {
        guard (0...1).contains(dt), vehicles.count <= maximumLaneVehicles,
              redStopPositionMeters.map({ $0.isFinite }) ?? true else { return false }
        guard !vehicles.isEmpty else { return true }
        let lane = vehicles[0].laneID
        var seen = Set<UInt64>()
        for vehicle in vehicles {
            guard vehicle.laneID == lane, seen.insert(vehicle.id).inserted,
                  vehicle.positionMeters.isFinite, (0...200).contains(vehicle.speedMPS),
                  (0.1...200).contains(vehicle.desiredSpeedMPS) else { return false }
        }
        let prior = vehicles.sorted {
            if $0.positionMeters != $1.positionMeters { return $0.positionMeters > $1.positionMeters }
            return $0.id < $1.id
        }
        for i in 1..<prior.count {
            let gap = prior[i - 1].positionMeters - prior[i].positionMeters
            guard gap.isFinite, gap >= 4.5 else { return false }
        }
        // A zero-time update neither reorders nor advances the owner's state.
        guard dt > 0 else { return true }

        var staged = prior
        for i in staged.indices {
            let current = prior[i]
            var gap: Double?
            var leadSpeed: Double?
            if i > 0 {
                gap = max(prior[i - 1].positionMeters - current.positionMeters - 4.5, 0.05)
                leadSpeed = prior[i - 1].speedMPS
            }
            var boundary: Double?
            if i > 0 {
                let limit = staged[i - 1].positionMeters - 4.5
                // Extremely large local lane coordinates can erase the
                // represented vehicle length. Refuse instead of overlapping.
                guard limit.isFinite, staged[i - 1].positionMeters - limit >= 4.5,
                      limit >= current.positionMeters else { return false }
                boundary = limit
            }
            if let stop = redStopPositionMeters, current.positionMeters <= stop {
                let stopGap = stop - current.positionMeters
                guard stopGap.isFinite else { return false }
                if gap == nil || stopGap < gap! {
                    gap = stopGap
                    leadSpeed = 0
                }
                boundary = min(boundary ?? stop, stop)
            }
            let accel = idmAcceleration(speed: current.speedMPS, desiredSpeed: current.desiredSpeedMPS,
                                        gapMeters: gap, leadSpeed: leadSpeed)
            let wantedSpeed = min(200, max(0, current.speedMPS + accel * dt))
            let proposed = current.positionMeters + wantedSpeed * dt
            guard proposed.isFinite, proposed >= current.positionMeters else { return false }
            if let boundary, proposed >= boundary {
                staged[i].positionMeters = boundary
                staged[i].speedMPS = 0
            } else {
                staged[i].positionMeters = proposed
                staged[i].speedMPS = wantedSpeed
            }
            if i > 0 {
                guard staged[i - 1].positionMeters - staged[i].positionMeters >= 4.5 else { return false }
            }
        }
        vehicles = staged
        return true
    }
}
