import Foundation
import simd

/// Four raycast wheels in chassis-local metres. The caller serializes the
/// complete vehicle tick and advances the physics world after applying forces.
public struct VehicleController: Sendable {
    public struct Wheel: Sendable {
        public let mount: SIMD3<Float>
        public let suspension: WheelSuspension
        public var drivetrain: WheelDrivetrain
        public let steers: Bool
        public let driven: Bool

        private var travel: Float
        private var steering: Float = 0
        private var spin: Double = 0

        /// Chassis-local hub transform after the last committed wheel step.
        /// Evaluate only when needed. Local +Z rolls forward about the +X axle.
        public var localPose: PhysicsTransform {
            let yaw = simd_quatf(angle: steering, axis: [0, 1, 0])
            let roll = simd_quatf(angle: Float(spin), axis: [1, 0, 0])
            return PhysicsTransform(position: mount - SIMD3(0, travel, 0), rotation: (yaw * roll).vector)
        }

        fileprivate mutating func recordPose(length: Float, steering: Float, seconds: Float) {
            travel = length
            self.steering = steering
            spin = (spin + Double(drivetrain.angularVelocity) * Double(seconds))
                .remainder(dividingBy: 2 * Double.pi)
        }

        public init?(mount: SIMD3<Float>, suspension: WheelSuspension, drivetrain: WheelDrivetrain,
                     steers: Bool, driven: Bool) {
            guard [mount.x, mount.y, mount.z].allSatisfy(\.isFinite),
                  simd_length_squared(mount) <= 400 else { return nil }
            self.mount = mount
            self.suspension = suspension
            self.travel = suspension.restLength
            self.drivetrain = drivetrain
            self.steers = steers
            self.driven = driven
        }
    }

    public private(set) var wheels: [Wheel]
    public init?(wheels: [Wheel]) {
        guard wheels.count == 4 else { return nil }
        self.wheels = wheels
    }

    /// Samples stationary and kinematic ground, then applies chassis impulses.
    /// Friction and tire lateral resistance are supplied by the caller.
    /// All wheel impulses are checked and applied together under the world lock.
    @discardableResult
    public mutating func apply(in world: PhysicsWorld, chassis: PhysicsBody, seconds: Float,
                               input: WheelDrivetrain.Input, friction: Float,
                               lateralResistance: Float) throws -> Int {
        guard friction.isFinite, (0...4).contains(friction) else { throw PhysicsError.invalidInput }
        return try apply(in: world, chassis: chassis, seconds: seconds, input: input,
                         frictionAtContact: { _ in friction }, lateralResistance: lateralResistance)
    }

    /// Resolve grip independently at each supporting ray hit, in wheel order.
    /// Sample a consistent surface snapshot without mutating the world. Return
    /// a coefficient in 0...4, capped by the tire, or throw to abort this tick
    /// before any wheel state or chassis impulses are committed.
    @discardableResult
    public mutating func apply(in world: PhysicsWorld, chassis: PhysicsBody, seconds: Float,
                               input: WheelDrivetrain.Input,
                               frictionAtContact: (PhysicsRayHit) throws -> Float,
                               lateralResistance: Float) throws -> Int {
        guard seconds.isFinite, (0.001...0.05).contains(seconds),
              lateralResistance.isFinite, (0...1_000_000).contains(lateralResistance) else {
            throw PhysicsError.invalidInput
        }
        let pose = try world.transform(of: chassis)
        let rotation = simd_quatf(ix: pose.rotation.x, iy: pose.rotation.y,
                                  iz: pose.rotation.z, r: pose.rotation.w)
        let down = rotation.act([0, -1, 0])
        let heading = rotation.act([0, 0, 1])
        var pending: [(SIMD3<Float>, SIMD3<Float>)] = []
        var nextWheels = wheels
        for index in wheels.indices {
            let wheel = wheels[index]
            let mount = pose.position + rotation.act(wheel.mount)
            let contact = try world.raycast(from: mount,
                displacement: down * (wheel.suspension.restLength + wheel.drivetrain.radius),
                filter: [.stationary, .kinematic])
            let controls = WheelDrivetrain.Input(throttle: wheel.driven ? input.throttle : 0,
                brake: input.brake, steering: wheel.steers ? input.steering : 0)
            let steer = controls.steering * wheel.drivetrain.maximumSteerRadians
            guard let hit = contact, hit.distance > 0, -simd_dot(down, hit.normal) >= 0.5 else {
                guard nextWheels[index].drivetrain.step(seconds: seconds, input: controls,
                    normal: -down, forward: heading, relativeVelocity: .zero,
                    normalLoad: 0, friction: 0) != nil else { throw PhysicsError.invalidInput }
                nextWheels[index].recordPose(length: wheel.suspension.restLength, steering: steer, seconds: seconds)
                continue
            }
            let friction = try frictionAtContact(hit)
            guard friction.isFinite, (0...4).contains(friction) else { throw PhysicsError.invalidInput }
            let alignment = -simd_dot(down, hit.normal)
            let projected = heading - hit.normal * simd_dot(heading, hit.normal)
            guard simd_length_squared(projected) > 0.000001 else { throw PhysicsError.invalidInput }
            let tangent = simd_normalize(projected)
            let relative = try world.velocity(at: hit.position, of: chassis)
                - world.velocity(at: hit.position, of: hit.body)
            let length = min(wheel.suspension.restLength, max(0, hit.distance - wheel.drivetrain.radius))
            let compression = -simd_dot(relative, hit.normal) / alignment
            let base = WheelSuspension.Contact(length: length, compressionVelocity: compression,
                normal: hit.normal, forward: tangent, longitudinalForce: 0, lateralForce: 0)
            guard let normalForce = wheel.suspension.force(contact: base) else { throw PhysicsError.invalidInput }
            let steered = tangent * cos(steer) + simd_cross(hit.normal, tangent) * sin(steer)
            let lateral = -simd_dot(relative, simd_cross(hit.normal, steered)) * lateralResistance
            guard let drive = nextWheels[index].drivetrain.step(seconds: seconds, input: controls,
                normal: hit.normal, forward: tangent, relativeVelocity: relative,
                normalLoad: normalForce.normalLoad, friction: min(friction, wheel.suspension.friction),
                lateralRequest: lateral) else { throw PhysicsError.invalidInput }
            let force = WheelSuspension.Contact(length: length, compressionVelocity: compression,
                normal: hit.normal, forward: drive.forward, longitudinalForce: drive.longitudinalForce,
                lateralForce: drive.lateralForce)
            guard let total = wheel.suspension.force(contact: force) else { throw PhysicsError.invalidInput }
            nextWheels[index].recordPose(length: length, steering: steer, seconds: seconds)
            pending.append((hit.position, total.world * seconds))
        }
        try world.applyPointImpulses(pending.map { (point: $0.0, impulse: $0.1) }, to: chassis)
        wheels = nextWheels
        return pending.count
    }
}
