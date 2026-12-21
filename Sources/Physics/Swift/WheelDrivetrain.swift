import Foundation
import simd

/// One wheel's bounded rotational dynamics. Call once per fixed simulation step.
/// The caller supplies contact velocity relative to the supporting body and
/// applies the resulting tire force at the contact point.
public struct WheelDrivetrain: Sendable {
    public let radius: Float
    public let inertia: Float
    public let driveTorque: Float
    public let brakeTorque: Float
    public let slipStiffness: Float
    public let maximumSteerRadians: Float
    public private(set) var angularVelocity: Float = 0

    mutating func restoreSpeed(_ speed: Float) throws {
        guard speed.isFinite, abs(speed) <= 2_000 else { throw PhysicsError.invalidInput }
        angularVelocity = speed
    }

    public init?(radius: Float, inertia: Float, driveTorque: Float, brakeTorque: Float,
                 slipStiffness: Float, maximumSteerRadians: Float) {
        guard radius.isFinite, (0.05...2).contains(radius),
              inertia.isFinite, (0.01...10_000).contains(inertia),
              driveTorque.isFinite, (0...100_000).contains(driveTorque),
              brakeTorque.isFinite, (0...100_000).contains(brakeTorque),
              slipStiffness.isFinite, (0...1_000_000).contains(slipStiffness),
              maximumSteerRadians.isFinite, (0...1.2).contains(maximumSteerRadians) else { return nil }
        self.radius = radius
        self.inertia = inertia
        self.driveTorque = driveTorque
        self.brakeTorque = brakeTorque
        self.slipStiffness = slipStiffness
        self.maximumSteerRadians = maximumSteerRadians
    }

    public struct Input: Sendable {
        public let throttle: Float
        public let brake: Float
        public let steering: Float
        public init(throttle: Float = 0, brake: Float = 0, steering: Float = 0) {
            self.throttle = throttle
            self.brake = brake
            self.steering = steering
        }
        /// Input loss releases throttle and applies full braking.
        public static let disconnected = Input(brake: 1)
    }

    public struct Output: Sendable {
        public let forward: SIMD3<Float>
        /// Signed tread speed minus relative ground speed before integration (m/s).
        public let longitudinalSlip: Float
        public let longitudinalForce: Float
        public let angularVelocity: Float
        public let lateralForce: Float
    }

    /// Normal load and coefficient are zero when the wheel has no contact.
    /// The supplied tangent and normal must form an orthonormal world-space basis.
    /// The lateral request shares the same friction circle. Apply both returned
    /// forces through WheelSuspension with the same normal load and friction.
    public mutating func step(seconds: Float, input: Input, normal: SIMD3<Float>,
                              forward: SIMD3<Float>, relativeVelocity: SIMD3<Float>,
                              normalLoad: Float, friction: Float, lateralRequest: Float = 0) -> Output? {
        guard seconds.isFinite, (0.001...0.05).contains(seconds),
              input.throttle.isFinite, (-1...1).contains(input.throttle),
              input.brake.isFinite, (0...1).contains(input.brake),
              input.steering.isFinite, (-1...1).contains(input.steering),
              normalLoad.isFinite, (0...10_000_000).contains(normalLoad),
              friction.isFinite, (0...4).contains(friction),
              lateralRequest.isFinite, abs(lateralRequest) <= 10_000_000,
              [normal.x, normal.y, normal.z, forward.x, forward.y, forward.z,
               relativeVelocity.x, relativeVelocity.y, relativeVelocity.z].allSatisfy(\.isFinite),
              abs(simd_length_squared(normal) - 1) <= 0.001,
              abs(simd_length_squared(forward) - 1) <= 0.001,
              abs(simd_dot(normal, forward)) <= 0.001,
              simd_length_squared(relativeVelocity) <= 1_000_000 else { return nil }
        let angle = input.steering * maximumSteerRadians
        let direction = forward * cos(angle) + simd_cross(normal, forward) * sin(angle)
        let slip = angularVelocity * radius - simd_dot(relativeVelocity, direction)
        let limit = normalLoad * friction
        let denominator = 1 + seconds * slipStiffness * radius * radius / inertia
        let requested = SIMD2(slip * slipStiffness / denominator, lateralRequest)
        let magnitude = simd_length(requested)
        let scale: Float = magnitude > limit ? limit / magnitude : 1
        let force = requested.x * scale
        let lateral = requested.y * scale
        let accelerated = angularVelocity + seconds * (input.throttle * driveTorque - force * radius) / inertia
        let reduction = input.brake * brakeTorque * seconds / inertia
        let next = max(-2_000, min(2_000, accelerated > 0 ? max(0, accelerated - reduction) : min(0, accelerated + reduction)))
        guard next.isFinite else { return nil }
        angularVelocity = next
        return Output(forward: direction, longitudinalSlip: slip,
                      longitudinalForce: force, angularVelocity: next, lateralForce: lateral)
    }
}

/// A game owns occupants and collision geometry. This value tracks one seat
/// and requires the caller's current collision clearance result for each exit.
public struct VehicleSeat: Sendable {
    public enum State: Equatable, Sendable { case empty, occupied }
    public private(set) var state: State = .empty
    public init() {}

    @discardableResult public mutating func enter() -> Bool {
        guard state == .empty else { return false }
        state = .occupied
        return true
    }

    /// Try up to eight game-authored offsets, in preference order, in the
    /// current vehicle frame (metres). The caller checks the swept path and
    /// landing pose against the same collision snapshot. Throw on query failure.
    /// Refusal or a throw leaves the occupant in place.
    public mutating func exit(candidates: [SIMD3<Float>], maximumDistance: Float,
                              isClear: (SIMD3<Float>) throws -> Bool) rethrows -> SIMD3<Float>? {
        guard state == .occupied, (1...8).contains(candidates.count),
              maximumDistance.isFinite, maximumDistance > 0,
              candidates.allSatisfy({ offset in
                  let length = simd_length(SIMD3<Double>(offset))
                  return length > 0 && length <= Double(maximumDistance)
              }) else { return nil }
        for offset in candidates where try isClear(offset) {
            state = .empty
            return offset
        }
        return nil
    }

    @discardableResult public mutating func exit(clearance: Bool) -> Bool {
        guard state == .occupied, clearance else { return false }
        state = .empty
        return true
    }
}
