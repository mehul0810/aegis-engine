import AegisCore
import AegisPhysics
import simd

/// Four physically disjoint pedestrian plazas and ten separate vehicle lanes.
/// The Jolt character limit is per world. No cross-world contact is assumed.
final class PopulationStreet {
    struct Plaza {
        let world: PhysicsWorld
        let characters: [PhysicsCharacter]
        var minds: [NPCDecision]
        var positions: [SIMD2<Double>]
        var velocities: [SIMD2<Double>]
    }
    struct Car {
        var state = PlanarVehicleMotion.State()!
        var x: Double
        let z: Double
    }
    private var plazas = [Plaza]()
    private var cars = (0..<100).map { Car(x: Double($0 % 10) * 12, z: Double($0 / 10) * 5) }
    private let vehicle = PlanarVehicleMotion.Configuration(forwardSpeedLimit: 10, reverseSpeedLimit: 2,
        forwardAcceleration: 3, reverseAcceleration: 1, brakingAcceleration: 5, rollingResistance: 0.1,
        linearDrag: 0.02, quadraticDrag: 0.001, directionChangeDelay: 0.2)!
    private let grid = NPCNavigationGrid(revision: 1, width: 16, height: 16,
        walkable: Array(repeating: true, count: 256), blockers: [])!
    private let clip: SkeletalClip
    private(set) var poses = 0
    private(set) var paths = 0
    private(set) var carSteps = 0
    private(set) var poseSum: Double = 0
    private(set) var travel: Double = 0
    private(set) var braking = 0

    init() throws {
        let rest = Skeleton.Transform()!
        let rig = Skeleton(id: 1, joints: [.init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest)], maximumJoints: 2)!
        let lifted = Skeleton.Transform(translation: [0, 0.1, 0])!
        clip = SkeletalClip(skeleton: rig, durationSeconds: 1, tracks: [.init(jointIndex: 1, keyframes: [
            .init(timeSeconds: 0, transform: rest), .init(timeSeconds: 0.5, transform: lifted),
            .init(timeSeconds: 1, transform: rest)])], maximumKeyframes: 3)!
        for count in [13, 13, 12, 12] {
            let world = try PhysicsWorld(maxBodies: 4)
            _ = try world.createBox(position: [8, -0.5, 8], halfExtent: [10, 0.5, 10], motion: .stationary)
            let points = (0..<count).map { SIMD2<Double>(2, Double($0 + 1)) }
            let characters = try points.map {
                try world.createCapsuleCharacter(feet: [Float($0.x), 0, Float($0.y)], radius: 0.3, cylinderHalfHeight: 0.6)
            }
            let mind = NPCDecision(memoryCapacity: 4, memoryTicks: 60, sightRadius: 16, cosHalfFOV: -1)!
            plazas.append(Plaza(world: world, characters: characters, minds: Array(repeating: mind, count: count),
                positions: points, velocities: Array(repeating: .zero, count: count)))
        }
    }

    private func walk(_ plaza: inout Plaza, tick: UInt64, first: Int, actions: [UInt64]) throws {
        let neighbors = try TrafficNeighborhood(actors: plaza.positions.indices.map { i in
            .init(id: UInt64(first + i), position: plaza.positions[i], velocity: plaza.velocities[i], radius: 0.3)
        })
        var inputs = [PhysicsCharacterInput]()
        for i in plaza.positions.indices {
            let id = first + i
            let point = plaza.positions[i]
            let cell = SIMD2<Int>(Int(point.x.rounded()), Int(point.y.rounded()))
            let goal = SIMD2<Int>(actions[id] == 1 ? 13 : 2, i + 1)
            let decision = try plaza.minds[i].advance(tick: tick, observer: cell, facing: [1, 0],
                stimuli: [.init(id: 1, cell: goal, visible: true, hearingRadius: 0, strength: 1)],
                grid: grid, routeExpansionBudget: 256, hasLineOfSight: { _, _ in true },
                utility: { observation, _ in observation.strength })
            guard decision.attention?.cell == goal, case .path(let route) = decision.route,
                  route.last == goal else { throw PopulationCheck.Failure.navigation }
            paths += 1
            let target = route.first(where: { $0 != cell }) ?? goal
            let desired = SIMD2<Double>(Double(target.x), Double(target.y)) - point
            let choice = try neighbors.choose(actor: UInt64(id), preferred: desired * 3, maxSpeed: 1.4, horizon: 0.2)
            let velocity: SIMD2<Double>
            switch choice {
            case .avoidance(.velocity(let chosen)): velocity = chosen
            case .avoidance(.blocked): velocity = .zero
            default: throw PopulationCheck.Failure.traffic
            }
            guard let pose = clip.sample(at: Double(tick + UInt64(id)) / 60, wrap: .loop) else {
                throw PopulationCheck.Failure.navigation
            }
            poseSum += Double(pose.locals[1].translation.y)
            poses += 1
            inputs.append(.init(character: plaza.characters[i],
                horizontalVelocity: [Float(velocity.x), 0, Float(velocity.y)], headingRadians: velocity.x >= 0 ? 1.57 : -1.57))
        }
        try plaza.world.step(seconds: 1.0 / 60, moving: inputs)
        for i in plaza.positions.indices {
            let body = try plaza.world.characterState(of: plaza.characters[i])
            let position = SIMD2<Double>(Double(body.transform.position.x), Double(body.transform.position.z))
            let delta = position - plaza.positions[i]
            guard simd_length(delta) <= 0.03, abs(body.transform.position.y) < 0.05 else {
                throw PopulationCheck.Failure.traffic
            }
            travel += simd_length(delta)
            plaza.positions[i] = position
            plaza.velocities[i] = delta * 60
        }
    }

    func step(tick: UInt64, actions: [UInt64]) throws {
        var first = 0
        for i in plazas.indices {
            try walk(&plazas[i], tick: tick, first: first, actions: actions)
            first += plazas[i].characters.count
        }
        let traffic = try TrafficNeighborhood(actors: cars.indices.map { i in
            .init(id: UInt64(i + 110500), position: [cars[i].x, cars[i].z],
                  velocity: [Double(cars[i].state.speed), 0], radius: 1.8)
        })
        for i in cars.indices {
            let red = (Int(tick) + i / 10 * 13) % 300 >= 210
            guard let proposed = PlanarVehicleMotion.advance(cars[i].state, throttle: red ? -1 : 1,
                seconds: 1.0 / 60, configuration: vehicle) else { throw PopulationCheck.Failure.traffic }
            let speed = max(0, Double(proposed.speed))
            let choice = try traffic.choose(actor: UInt64(i + 110500), preferred: [speed, 0], maxSpeed: 10, horizon: 0.6)
            guard case .avoidance(.velocity(let safe)) = choice, safe.x >= 0, abs(safe.y) < 1e-6,
                  let next = PlanarVehicleMotion.State(speed: Float(safe.x), directionDelay: proposed.directionDelay) else { throw PopulationCheck.Failure.traffic }
            if cars[i].state.speed > next.speed { braking += 1 }
            cars[i].state = next
            cars[i].x += safe.x / 60
            carSteps += 1
        }
    }

    var positions: [Double] {
        var result = plazas.flatMap { $0.positions.flatMap { [$0.x, $0.y] } }
        for car in cars {
            result.append(contentsOf: [car.x, Double(car.state.speed), Double(car.state.directionDelay)])
        }
        return result
    }
}
