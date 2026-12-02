import Foundation

/// A bounded longitudinal vehicle model. The game owns steering, collision and wheel contact.
public enum PlanarVehicleMotion {
    public struct Configuration: Equatable, Sendable {
        public let forwardSpeedLimit: Float
        public let reverseSpeedLimit: Float
        public let forwardAcceleration: Float
        public let reverseAcceleration: Float
        public let brakingAcceleration: Float
        public let rollingResistance: Float
        public let linearDrag: Float
        public let quadraticDrag: Float
        public let directionChangeDelay: Float
        public let poweredTaper: Float

        /// Speeds use metres per second, accelerations use metres per second squared,
        /// and delay uses seconds. Drag coefficients are applied to speed in SI units.
        public init?(forwardSpeedLimit: Float, reverseSpeedLimit: Float,
                     forwardAcceleration: Float, reverseAcceleration: Float,
                     brakingAcceleration: Float, rollingResistance: Float,
                     linearDrag: Float, quadraticDrag: Float, directionChangeDelay: Float,
                     poweredTaper: Float = 0.54) {
            let positive = [forwardSpeedLimit, reverseSpeedLimit, forwardAcceleration,
                            reverseAcceleration, brakingAcceleration]
            let nonnegative = [rollingResistance, linearDrag, quadraticDrag, directionChangeDelay]
            guard positive.allSatisfy({ $0.isFinite && $0 > 0 }),
                  nonnegative.allSatisfy({ $0.isFinite && $0 >= 0 }),
                  poweredTaper.isFinite, (0...1).contains(poweredTaper) else { return nil }
            self.forwardSpeedLimit = forwardSpeedLimit
            self.reverseSpeedLimit = reverseSpeedLimit
            self.forwardAcceleration = forwardAcceleration
            self.reverseAcceleration = reverseAcceleration
            self.brakingAcceleration = brakingAcceleration
            self.rollingResistance = rollingResistance
            self.linearDrag = linearDrag
            self.quadraticDrag = quadraticDrag
            self.directionChangeDelay = directionChangeDelay
            self.poweredTaper = poweredTaper
        }
    }

    public struct State: Equatable, Sendable {
        public let speed: Float
        public let directionDelay: Float

        public init?(speed: Float = 0, directionDelay: Float = 0) {
            guard speed.isFinite, directionDelay.isFinite, directionDelay >= 0 else { return nil }
            self.speed = speed
            self.directionDelay = directionDelay
        }
    }

    /// Integrates one fixed step. Opposite input brakes to a stop before selecting
    /// the new direction. Invalid or unrepresentable inputs return nil.
    public static func advance(_ state: State, throttle: Float, seconds: Float,
                               configuration c: Configuration) -> State? {
        guard throttle.isFinite, (-1...1).contains(throttle),
              seconds.isFinite, (0...0.1).contains(seconds) else { return nil }
        if seconds == 0 { return state }

        let current = Double(state.speed)
        let input = Double(throttle)
        let dt = Double(seconds)
        let magnitude = abs(current)
        let drag = Double(c.rollingResistance) + Double(c.linearDrag) * magnitude
            + Double(c.quadraticDrag) * magnitude * magnitude
        var next = current
        var delay = Double(state.directionDelay)

        if current * input < 0 {
            let deceleration = Double(c.brakingAcceleration)
            next = copysign(max(0, magnitude - deceleration * dt), current)
            if next == 0 { delay = Double(c.directionChangeDelay) }
        } else if input == 0 {
            next = copysign(max(0, magnitude - drag * dt), current)
            delay = max(0, delay - dt)
        } else if delay > 0 && magnitude == 0 {
            delay = max(0, delay - dt)
        } else {
            delay = max(0, delay - dt)
            let limit = input > 0 ? Double(c.forwardSpeedLimit) : Double(c.reverseSpeedLimit)
            let acceleration = input > 0 ? Double(c.forwardAcceleration) : Double(c.reverseAcceleration)
            let power = magnitude > limit ? 0 : abs(input) * acceleration
                * max(0, 1 - Double(c.poweredTaper) * magnitude / limit)
            // Coast resistance also slows a vehicle already above its limit.
            let overspeedDrag = magnitude > limit ? drag : 0
            let nextMagnitude = max(0, magnitude + (power - overspeedDrag) * dt)
            // An already overspeed vehicle slows under drag without an artificial
            // jump to the limit. Propulsion cannot increase its overspeed.
            next = copysign(magnitude > limit ? min(magnitude, nextMagnitude) : min(limit, nextMagnitude), input)
        }
        guard next.isFinite, delay.isFinite,
              abs(next) <= Double(Float.greatestFiniteMagnitude),
              delay <= Double(Float.greatestFiniteMagnitude) else { return nil }
        return State(speed: Float(next), directionDelay: Float(delay))
    }
}
