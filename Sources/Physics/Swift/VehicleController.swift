import AegisPhysicsBridge
import Foundation
import simd

/// Four raycast wheels in chassis-local metres. The caller serializes the
/// complete vehicle tick. Only step advances the physics world.
public struct VehicleController: Sendable {
    /// Sampled before applying impulses. A supporting ray may carry zero load.
    public struct Contact: Equatable, Sendable {
        public let position: SIMD3<Float>
        public let normal: SIMD3<Float>
        public let normalLoad: Float  // N
        public let friction: Float
        public let longitudinalSlip: Float  // tread minus ground speed, m/s
        public let lateralSlip: Float  // relative speed toward the wheel's right, m/s
    }

    public struct Wheel: Sendable {
        public let mount: SIMD3<Float>
        public let suspension: WheelSuspension
        public var drivetrain: WheelDrivetrain
        public let steers: Bool
        public let driven: Bool

        /// Last successful apply only. Nil before sampling, in air and after restore.
        public fileprivate(set) var contact: Contact?
        public var suspensionLength: Float { travel }

        fileprivate var travel: Float
        fileprivate var steering: Float = 0
        fileprivate var spin: Double = 0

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
        let next = try prepare(in: world, chassis: chassis, seconds: seconds, input: input,
                               frictionAtContact: frictionAtContact, lateralResistance: lateralResistance)
        try world.applyPointImpulses(next.contacts, to: chassis)
        wheels = next.wheels
        return next.contacts.count
    }

    /// Applies one fresh driver command only while the expected occupant owns
    /// this chassis. Use nil input on focus/disconnect loss or an empty seat;
    /// the existing disconnected policy releases throttle and brakes. A stale
    /// seat handoff throws before sampling wheels or mutating the world.
    /// The caller serializes seat transitions and the full simulation tick and
    /// discards queued commands on every handoff (including same-driver reentry).
    @discardableResult
    public mutating func applyOccupantInput(in world: PhysicsWorld, chassis: PhysicsBody,
                                           expectedDriver: PhysicsCharacter?, seconds: Float,
                                           input: WheelDrivetrain.Input?, friction: Float,
                                           lateralResistance: Float) throws -> Int {
        guard try world.driver(of: chassis) == expectedDriver else { throw PhysicsError.invalidInput }
        if let _ = input, expectedDriver == nil { throw PhysicsError.invalidInput }
        return try apply(in: world, chassis: chassis, seconds: seconds, input: input ?? .disconnected,
                         friction: friction, lateralResistance: lateralResistance)
    }

    /// Admission-specific driver input. Unlike the immediate driver-handle
    /// overload, an old command cannot survive exit and reentry by the same
    /// driver. Nil lease/input is valid only for an empty seat (braking).
    /// Serialize this call and seat transitions on the game simulation executor.
    @discardableResult
    public mutating func applyOccupantInput(in world: PhysicsWorld, chassis: PhysicsBody,
                                           expectedLease: VehicleSeatLease?, seconds: Float,
                                           input: WheelDrivetrain.Input?, friction: Float,
                                           lateralResistance: Float) throws -> Int {
        guard try world.vehicleSeatLease(of: chassis) == expectedLease else {
            throw PhysicsError.invalidInput
        }
        if input != nil && expectedLease == nil { throw PhysicsError.invalidInput }
        return try apply(in: world, chassis: chassis, seconds: seconds, input: input ?? .disconnected,
                         friction: friction, lateralResistance: lateralResistance)
    }

    public static let maximumBatchCount = Int(AEGIS_PHYSICS_MAX_VEHICLE_BATCH)

    public struct Entry: Sendable {
        public let id: UInt64
        public let chassis: PhysicsBody
        public fileprivate(set) var controller: VehicleController
        public var input: WheelDrivetrain.Input

        public init(id: UInt64, chassis: PhysicsBody, controller: VehicleController, input: WheelDrivetrain.Input) {
            self.id = id
            self.chassis = chassis
            self.controller = controller
            self.input = input
        }
    }

    /// Prepare all wheel contacts in stable ID order and commit the impulses together.
    /// Serialize the entire call and subsequent world step. The grip callback must
    /// read an immutable surface snapshot and must not mutate the world.
    @discardableResult
    public static func apply(_ entries: inout [Entry], in world: PhysicsWorld, seconds: Float,
                             frictionAtContact: (UInt64, PhysicsRayHit) throws -> Float,
                             lateralResistance: Float) throws -> Int {
        let batch = try prepareBatch(entries, in: world, seconds: seconds, frictionAtContact: frictionAtContact,
                                     lateralResistance: lateralResistance)
        try world.applyImpulseGroups(batch.groups)
        entries = batch.entries
        return batch.contacts
    }

    /// Serialize the entire call and use a pure grip callback as for apply. A refused grant
    /// consumes no wheel state, impulses or time. Rebuild on simulationFailed. Do not step again.
    public static func step(_ entries: inout [Entry], in world: PhysicsWorld, seconds: Float,
                            sharedWorkerLimit: Int, scratchBudgetBytes: Int,
                            frictionAtContact: (UInt64, PhysicsRayHit) throws -> Float,
                            lateralResistance: Float) throws -> (contacts: Int, workers: Int) {
        let batch = try prepareBatch(entries, in: world, seconds: seconds, frictionAtContact: frictionAtContact,
                                     lateralResistance: lateralResistance)
        let workers = try world.stepVehicles(seconds: seconds, groups: batch.groups,
                                             sharedWorkerLimit: sharedWorkerLimit, scratchBudgetBytes: scratchBudgetBytes)
        entries = batch.entries
        return (batch.contacts, workers)
    }

    private static func prepareBatch(_ entries: [Entry], in world: PhysicsWorld, seconds: Float,
                                     frictionAtContact: (UInt64, PhysicsRayHit) throws -> Float,
                                     lateralResistance: Float) throws
        -> (entries: [Entry], groups: [PhysicsWorld.ImpulseGroup], contacts: Int) {
        guard !entries.isEmpty, entries.count <= maximumBatchCount,
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.chassis)).count == entries.count else { throw PhysicsError.invalidInput }
        var staged = entries
        var groups = [PhysicsWorld.ImpulseGroup]()
        groups.reserveCapacity(entries.count)
        for index in entries.indices.sorted(by: { entries[$0].id < entries[$1].id }) {
            let entry = entries[index]
            let next = try entry.controller.prepare(in: world, chassis: entry.chassis, seconds: seconds,
                input: entry.input, frictionAtContact: { try frictionAtContact(entry.id, $0) },
                lateralResistance: lateralResistance)
            staged[index].controller.wheels = next.wheels
            groups.append((entry.chassis, next.contacts))
        }
        return (staged, groups, groups.reduce(0) { $0 + $1.contacts.count })
    }

    private func prepare(in world: PhysicsWorld, chassis: PhysicsBody, seconds: Float,
                         input: WheelDrivetrain.Input, frictionAtContact: (PhysicsRayHit) throws -> Float,
                         lateralResistance: Float) throws -> (wheels: [Wheel], contacts: [PhysicsWorld.PointImpulse]) {
        guard seconds.isFinite, (0.001...0.05).contains(seconds),
              lateralResistance.isFinite, (0...1_000_000).contains(lateralResistance) else {
            throw PhysicsError.invalidInput
        }
        let pose = try world.transform(of: chassis)
        let rotation = simd_quatf(ix: pose.rotation.x, iy: pose.rotation.y,
                                  iz: pose.rotation.z, r: pose.rotation.w)
        let down = rotation.act([0, -1, 0])
        let heading = rotation.act([0, 0, 1])
        var pending = [PhysicsWorld.PointImpulse]()
        pending.reserveCapacity(4)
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
                nextWheels[index].contact = nil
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
            let lateralSlip = simd_dot(relative, simd_cross(hit.normal, steered))
            let grip = min(friction, wheel.suspension.friction)
            guard let drive = nextWheels[index].drivetrain.step(seconds: seconds, input: controls,
                normal: hit.normal, forward: tangent, relativeVelocity: relative,
                normalLoad: normalForce.normalLoad, friction: grip,
                lateralRequest: -lateralSlip * lateralResistance) else { throw PhysicsError.invalidInput }
            let force = WheelSuspension.Contact(length: length, compressionVelocity: compression,
                normal: hit.normal, forward: drive.forward, longitudinalForce: drive.longitudinalForce,
                lateralForce: drive.lateralForce)
            guard let total = wheel.suspension.force(contact: force) else { throw PhysicsError.invalidInput }
            nextWheels[index].contact = Contact(position: hit.position, normal: hit.normal,
                normalLoad: total.normalLoad, friction: grip, longitudinalSlip: drive.longitudinalSlip,
                lateralSlip: lateralSlip)
            nextWheels[index].recordPose(length: length, steering: steer, seconds: seconds)
            pending.append((hit.position, total.world * seconds))
        }
        return (nextWheels, pending)
    }
}

extension VehicleController {
    /// A fixed-size motion record for a matching four-wheel chassis configuration.
    /// The game binds geometry, mass, surfaces and world frame through configurationID.
    public static let checkpointBytes = 420

    private func header(vehicleID: UInt64, configurationID: UInt64, tick: UInt64) -> Data {
        var bytes = Data("AEGVEH01".utf8)
        for id in [vehicleID, configurationID, tick] {
            withUnsafeBytes(of: id.bigEndian) { bytes.append(contentsOf: $0) }
        }
        for wheel in wheels {
            let s = wheel.suspension, d = wheel.drivetrain
            let values: [Float] = [wheel.mount.x, wheel.mount.y, wheel.mount.z, s.restLength, s.springRate,
                s.damping, s.maximumLoad, s.friction, d.radius, d.inertia, d.driveTorque, d.brakeTorque,
                d.slipStiffness, d.maximumSteerRadians, wheel.steers ? 1 : 0, wheel.driven ? 1 : 0]
            for v in values { withUnsafeBytes(of: v.bitPattern.bigEndian) { bytes.append(contentsOf: $0) } }
        }
        return bytes
    }

    /// Capture after the world step, under the caller's serialized vehicle tick.
    public func checkpoint(motion: PhysicsWorld.BodyMotion, vehicleID: UInt64,
                           configurationID: UInt64, tick: UInt64) -> Data {
        var bytes = header(vehicleID: vehicleID, configurationID: configurationID, tick: tick)
        let p = motion.transform.position, q = motion.transform.rotation
        let v = motion.linearVelocity, w = motion.angularVelocity
        for f in [p.x, p.y, p.z, q.x, q.y, q.z, q.w, v.x, v.y, v.z, w.x, w.y, w.z] {
            withUnsafeBytes(of: f.bitPattern.bigEndian) { bytes.append(contentsOf: $0) }
        }
        for wheel in wheels {
            for f in [wheel.travel, wheel.steering, wheel.drivetrain.angularVelocity] {
                withUnsafeBytes(of: f.bitPattern.bigEndian) { bytes.append(contentsOf: $0) }
            }
            withUnsafeBytes(of: wheel.spin.bitPattern.bigEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    /// Decode into values only. Validate game state before admitting a new body.
    public func restoring(_ data: Data, vehicleID: UInt64, configurationID: UInt64, tick: UInt64) throws
        -> (controller: Self, motion: PhysicsWorld.BodyMotion) {
        guard data.count == Self.checkpointBytes else { throw PhysicsError.invalidInput }
        let expected = header(vehicleID: vehicleID, configurationID: configurationID, tick: tick)
        guard data.starts(with: expected) else { throw PhysicsError.invalidInput }
        var index = data.startIndex + expected.count
        func read<T: FixedWidthInteger>(_ type: T.Type) -> T {
            let end = index + MemoryLayout<T>.size
            defer { index = end }
            return data[index..<end].reduce(T.zero) { ($0 << 8) | T($1) }
        }
        func scalar() -> Float { Float(bitPattern: read(UInt32.self)) }
        func vector() -> SIMD3<Float> { [scalar(), scalar(), scalar()] }
        let pose = PhysicsTransform(position: vector(), rotation: [scalar(), scalar(), scalar(), scalar()])
        let motion = try PhysicsWorld.BodyMotion(transform: pose, linear: vector(), angular: vector())
        var restored = self
        for i in wheels.indices {
            let travel = scalar(), steering = scalar(), speed = scalar()
            let spin = Double(bitPattern: read(UInt64.self))
            let limit = wheels[i].steers ? wheels[i].drivetrain.maximumSteerRadians : 0
            guard (0...wheels[i].suspension.restLength).contains(travel),
                  abs(steering) <= limit, abs(spin) <= Double.pi else { throw PhysicsError.invalidInput }
            try restored.wheels[i].drivetrain.restoreSpeed(speed)
            restored.wheels[i].contact = nil
            restored.wheels[i].travel = travel
            restored.wheels[i].steering = steering
            restored.wheels[i].spin = spin
        }
        return (restored, motion)
    }
}
