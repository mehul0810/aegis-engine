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
            guard greenDuration > 0, yellowDuration > 0, redDuration > 0,
                  pedestrianPhaseDuration >= 0 else { return nil }
            self.greenDuration = greenDuration
            self.yellowDuration = yellowDuration
            self.redDuration = redDuration
            self.pedestrianPhaseDuration = pedestrianPhaseDuration
        }

        public mutating func advance(_ dt: Double) {
            guard dt.isFinite, dt >= 0 else { return }
            elapsed = (elapsed + dt).truncatingRemainder(dividingBy: cycleDuration)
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
        let v = max(speed, 0)
        let v0 = max(desiredSpeed, 0.1)
        let freeTerm = 1.0 - pow(v / v0, 4.0)
        guard let gap = gapMeters else {
            return maxAccel * freeTerm
        }
        let s = max(gap, 0.05)
        let deltaV = v - (leadSpeed ?? 0)
        let sStar = minGap + max(0.0, v * headwaySeconds + (v * deltaV) / (2.0 * sqrt(maxAccel * comfortDecel)))
        let interaction = pow(sStar / s, 2.0)
        return max(-9.0, min(maxAccel, maxAccel * (freeTerm - interaction)))
    }

    /// Steps vehicles within one lane deterministically with spacing guarantees.
    public static func stepLane(_ vehicles: inout [VehicleState],
                                dt: Double,
                                redStopPositionMeters: Double? = nil) {
        guard dt.isFinite, dt > 0, !vehicles.isEmpty else { return }
        vehicles.sort { $0.positionMeters > $1.positionMeters } // front vehicle first

        for i in vehicles.indices {
            var gap: Double?
            var leadSpeed: Double?
            if i > 0 {
                gap = max(vehicles[i - 1].positionMeters - vehicles[i].positionMeters - 4.5, 0.05)
                leadSpeed = vehicles[i - 1].speedMPS
            }
            if let stop = redStopPositionMeters, vehicles[i].positionMeters <= stop {
                let stopGap = stop - vehicles[i].positionMeters
                if gap == nil || stopGap < gap! {
                    gap = stopGap
                    leadSpeed = 0
                }
            }
            let accel = idmAcceleration(speed: vehicles[i].speedMPS,
                                        desiredSpeed: vehicles[i].desiredSpeedMPS,
                                        gapMeters: gap,
                                        leadSpeed: leadSpeed)
            let nextSpeed = max(0, vehicles[i].speedMPS + accel * dt)
            vehicles[i].speedMPS = nextSpeed
            vehicles[i].positionMeters += nextSpeed * dt
        }
    }
}
