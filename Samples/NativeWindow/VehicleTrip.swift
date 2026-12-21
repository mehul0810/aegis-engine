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
        let feet: SIMD3<Float>?
        let facing: Float
        let gait: Int
        let focus: SIMD3<Float>
        let yaw: Float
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

    init() throws {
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
        if interact {
            if state.driving {
                let exit = try world.exitVehicle(chassis, character: driver,
                    offsets: [[-1.9, 0, 0], [1.9, 0, 0]], maximumDistance: 2)
                message = exit == nil ? "Stop on level ground with a clear door" : "On foot"
            } else {
                let entered = try world.enterVehicle(chassis, character: driver,
                    seatFeet: [0, -0.75, 0], maximumDistance: 2.4)
                message = entered ? "Driving" : "Move closer to a clear door"
            }
        }
        let seated = try world.driver(of: chassis) == driver
        let changed = seated != state.driving
        // Only take hands off a centered wheel at rest. A drive request
        // reverses the current motion and leaves the brakes on until contact.
        let opening = openHands && !changed && state.speed < 0.05 && state.steering == 0
            && vertical == 0 && horizontal == 0
        let targetRelease = opening ? CoupeDriver.releaseTicks : 0
        let release = seated ? state.release + (targetRelease - state.release).signum() : 0
        let ready = seated && !changed && state.release == 0 && release == 0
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
                * ((changed ? 0 : 2) / max(1, simd_length(direction)))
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
        target.y = 0
        state = State(car: car, hubs: controller.wheels.map(\.localPose), contacts: Self.contactCount(controller), steering: lock, release: release, feet: feet, facing: facing, gait: gait,
                      focus: state.focus + (target - state.focus) * 0.12, yaw: yaw)
        ticks += 1
    }
}
