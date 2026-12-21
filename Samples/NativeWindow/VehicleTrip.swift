import AegisPhysics
import simd

/// Game-owned controls and test track. The world owns occupancy and all poses.
@MainActor
final class VehicleTrip {
    struct State: Equatable {
        let car: PhysicsWorld.BodyMotion
        let hubs: [PhysicsTransform]
        let contacts: Int
        let steering: Int
        let release: Int
        var door = Door()
        let feet: SIMD3<Float>?
        let facing: Float
        let gait: Int
        let focus: SIMD3<Float>
        let yaw: Float
        var boardingTick: Int? {
            guard door.traversal > 0 else { return nil }
            return driving ? CoupeBoarding.ticks - door.traversal : door.traversal
        }
        var driving: Bool { feet == nil }
        var speed: Float { simd_length(car.linearVelocity) }
        var forwardSpeed: Float {
            simd_dot(car.linearVelocity, simd_quatf(vector: car.transform.rotation).act([0, 0, 1]))
        }
    }

    static let walls: [(center: SIMD3<Float>, size: SIMD3<Float>)] = [
        ([-14, 0.6, 15], [0.4, 1.2, 60]), ([14, 0.6, 15], [0.4, 1.2, 60]),
        ([0, 0.6, -15], [28, 1.2, 0.4]), ([0, 0.6, 45], [28, 1.2, 0.4])
    ]
    let doors: Bool
    private let world: PhysicsWorld
    private let chassis: PhysicsBody
    private let driver: PhysicsCharacter
    private var controller: VehicleController
    private var stride: Float = 0
    private(set) var state: State
    private(set) var ticks: UInt64 = 0
    private(set) var message = "Approach the coupe"
    private static let dt: Float = 1 / 60

    private static func contactCount(_ controller: VehicleController) -> Int {
        controller.wheels.reduce(0) { $0 + ($1.contact == nil ? 0 : 1) }
    }

    init(doors: Bool = false) throws {
        self.doors = doors
        let world = try PhysicsWorld(maxBodies: 6)
        _ = try world.createBox(position: [0, -0.5, 15], halfExtent: [15, 0.5, 31], motion: .stationary)
        for wall in Self.walls {
            _ = try world.createBox(position: wall.center, halfExtent: wall.size / 2, motion: .stationary)
        }
        let chassis = try world.createBox(position: [0, 0.8, 0], halfExtent: [1.07, 0.38, 2.28],
                                          motion: .dynamic, mass: 1_000)
        var controller = try InteractionSimulation.crossingVehicle(trackHalfWidth: 0.8, axleOffset: 1.34)
        for _ in 0..<120 {
            try controller.apply(in: world, chassis: chassis, seconds: Self.dt, input: .disconnected,
                                 friction: 1, lateralResistance: 2_000)
            try world.step(seconds: Self.dt)
        }
        let start = SIMD3<Float>(-3.8, 0, 0)
        driver = try world.createCapsuleCharacter(feet: start, radius: 0.32, cylinderHalfHeight: 0.56)
        self.world = world
        self.chassis = chassis
        self.controller = controller
        state = try State(car: world.bodyMotion(of: chassis), hubs: controller.wheels.map(\.localPose), contacts: Self.contactCount(controller), steering: 0, release: 0,
                          feet: start, facing: -.pi / 2, gait: 0, focus: start, yaw: 0)
    }

    func step(horizontal: Float, vertical: Float, interact: Bool, openHands: Bool) throws {
        var door = state.door
        if doors {
            try updateDoor(&door, interact: interact)
        } else if interact {
            try transfer()
        }
        let busy = state.door.active || door.active
        let seated = try world.driver(of: chassis) == driver
        let changed = seated != state.driving
        // Only take hands off a centered wheel at rest. A drive request
        // reverses the current motion and leaves the brakes on until contact.
        let opening = !busy && openHands && !changed && state.speed < 0.05 && state.steering == 0
            && vertical == 0 && horizontal == 0
        let targetRelease = opening ? CoupeDriver.releaseTicks : 0
        let release = seated ? state.release + (targetRelease - state.release).signum() : 0
        let ready = !busy && seated && !changed && state.release == 0 && release == 0
        let desiredLock = ready ? Int(horizontal * 6) : 0
        let lock = state.steering + (desiredLock - state.steering).signum()
        let steering = Float(lock) * (0.65 / 6)
        let drive: WheelDrivetrain.Input
        if ready && vertical != 0 {
            let limit: Float = vertical > 0 ? 8 : 3
            let directed = state.forwardSpeed * vertical
            let throttle = min(0.75, max(0, limit - directed)) * vertical
            drive = directed < -0.05 ? .init(brake: 1, steering: steering)
                                     : .init(throttle: throttle, steering: steering)
        } else {
            drive = .init(brake: 1, steering: steering)
        }
        try controller.apply(in: world, chassis: chassis, seconds: Self.dt, input: drive,
                             friction: 1, lateralResistance: 2_000)
        var feet: SIMD3<Float>?
        var facing = state.facing
        var gait = 0
        var yaw = state.yaw
        if seated {
            try world.step(seconds: Self.dt)
        } else {
            let direction = SIMD3<Float>(horizontal, 0, vertical)
            let velocity = simd_quatf(angle: yaw, axis: [0, 1, 0]).act(direction)
                * ((changed || busy ? 0 : 2) / max(1, simd_length(direction)))
            if simd_length_squared(velocity) > 0 { facing = atan2(-velocity.x, -velocity.z) }
            try world.step(seconds: Self.dt, moving: driver, horizontalVelocity: velocity, headingRadians: facing)
            let position = try world.characterState(of: driver).transform.position
            if let last = state.feet {
                let delta = simd_distance(SIMD2(last.x, last.z), SIMD2(position.x, position.z))
                if delta > 0.001 {
                    stride = (stride + delta).truncatingRemainder(dividingBy: 1.6)
                    gait = 1 + Int(stride * 5) % 8
                }
            }
            feet = position
        }
        let car = try world.bodyMotion(of: chassis)
        if seated {
            let heading = simd_quatf(vector: car.transform.rotation).act([0, 0, 1])
            yaw = atan2(heading.x, heading.z)
        }
        var target = feet ?? car.transform.position
        if door.traversal > 0 {
            let outside = feet ?? car.transform.position + simd_quatf(vector: car.transform.rotation).act(Self.landing)
            let progress = CoupeBoarding.ease(door.traversal, CoupeBoarding.ticks)
            target = outside + (car.transform.position - outside) * (seated ? 1-progress : progress)
        }
        target.y = 0
        state = State(car: car, hubs: controller.wheels.map(\.localPose), contacts: Self.contactCount(controller), steering: lock, release: release, door: door, feet: feet, facing: facing, gait: gait,
                      focus: state.focus + (target - state.focus) * 0.12, yaw: yaw)
        ticks += 1
    }
}

extension VehicleTrip {
    /// Fixed-tick latch. Ownership changes only at the open stop, after
    /// rechecking the path. Cancellation closes from the current angle.
    struct Door: Equatable {
        static let hinge = SIMD3<Float>(-0.867, 0, 0.62)
        static let ticks = 36
        var step = 0
        var traversal = 0
        var closing = false
        var active: Bool { step != 0 }
        var angle: Float {
            let t = Float(step) / Float(Self.ticks)
            return (78 * Float.pi / 180) * t*t*(3-2*t)
        }
    }

    private static let anchor = SIMD3<Float>(0,-0.75,0)
    static let landing = SIMD3<Float>(-1.8,0,-1.1)

    private func transfer() throws {
        if state.driving {
            let exit = try world.exitVehicle(chassis, character: driver,
                offsets: doors ? [Self.landing] : [[-1.9,0,0], [1.9,0,0]], maximumDistance: doors ? 2.4 : 2)
            message = exit == nil ? "Stop on level ground with a clear door" : "On foot"
        } else {
            let entered = try world.enterVehicle(chassis, character: driver,
                seatFeet: Self.anchor, maximumDistance: 2.4)
            message = entered ? "Driving" : "Move closer to a clear door"
        }
    }

    private func canOpen() throws -> Bool {
        guard state.steering == 0, state.release == 0 else { return false }
        let pose = state.car.transform
        let rotation = simd_quatf(vector: pose.rotation)
        guard rotation.act([0,1,0]).y >= 0.9995,
              abs(pose.position.y - 0.75) <= 0.055 else { return false }
        let hinge = pose.position + rotation.act(Door.hinge + Self.anchor)
        // Only the four fixed yard walls and one player can obstruct this
        // lab door. Bound the complete sweep, including the mirror and trim.
        for wall in Self.walls {
            let delta = hinge - wall.center
            let dx = max(0, abs(delta.x) - wall.size.x/2)
            let dz = max(0, abs(delta.z) - wall.size.z/2)
            if hypot(dx,dz) <= 1.25 { return false }
        }
        if let feet = state.feet {
            let local = rotation.inverse.act(feet - pose.position)
            guard local.x < -1.35, local.z < -0.65,
                  hypot(feet.x - hinge.x, feet.z - hinge.z) > 1.25 + 0.36 else { return false }
            return try world.canEnterVehicle(chassis, character: driver, seatFeet: Self.anchor, maximumDistance: 2.4)
        }
        return try world.previewVehicleExit(chassis, character: driver, offsets: [Self.landing],
                                            maximumDistance: 2.4) != nil
    }

    private func updateDoor(_ door: inout Door, interact: Bool) throws {
        if !door.active && !interact { return }
        if door.active && interact && !door.closing {
            door.closing = true
            message = "Transfer cancelled"
        }
        if !door.closing {
            if try canOpen() {
                if door.step < Door.ticks {
                    door.step += 1
                    if door.step == 1 { message = "Opening door" }
                } else if door.traversal < CoupeBoarding.ticks - 1 {
                    door.traversal += 1
                } else {
                    try transfer()
                    if try (world.driver(of: chassis) == driver) != state.driving {
                        door.traversal = 0
                    }
                    door.closing = true
                }
                return
            }
            message = state.driving ? "Park and center the wheel with a clear door" : "Stand by the rear driver-side wheel"
            if !door.active { return }
            door.closing = true
        }
        if door.traversal > 0 {
            door.traversal -= 1
            return
        }
        door.step -= 1
        if !door.active { door.closing = false }
    }
}
