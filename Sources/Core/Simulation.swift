import Foundation
import simd

public struct Controls: Equatable, Sendable {
    public var throttle: Float
    public var steer: Float
    public var interact: Bool

    public init(throttle: Float = 0, steer: Float = 0, interact: Bool = false) {
        self.throttle = throttle
        self.steer = steer
        self.interact = interact
    }
}

public struct Pose: Equatable, Sendable {
    public var position: SIMD2<Float>
    public var heading: Float

    public init(position: SIMD2<Float>, heading: Float = 0) {
        self.position = position
        self.heading = heading
    }

    public var forward: SIMD2<Float> { [sin(heading), -cos(heading)] }
}

public struct SceneSnapshot: Equatable, Sendable {
    public var player: Pose
    public var car: Pose
    public var driving: Bool
    public var speed: Float
    public var goalReached: Bool
    public var controlledPose: Pose { driving ? car : player }
}

public struct Bounds: Equatable, Sendable {
    public let lower: SIMD2<Float>
    public let upper: SIMD2<Float>

    public init(_ lower: SIMD2<Float>, _ upper: SIMD2<Float>) {
        precondition(lower.x.isFinite && lower.y.isFinite && upper.x.isFinite && upper.y.isFinite)
        precondition(lower.x <= upper.x && lower.y <= upper.y)
        self.lower = lower
        self.upper = upper
    }

    public func contains(_ point: SIMD2<Float>, margin: Float = 0) -> Bool {
        point.x >= lower.x - margin && point.x <= upper.x + margin
            && point.y >= lower.y - margin && point.y <= upper.y + margin
    }

    func clamp(_ point: SIMD2<Float>, margin: Float) -> SIMD2<Float> {
        simd_clamp(point, lower + SIMD2(repeating: margin), upper - SIMD2(repeating: margin))
    }
}

public struct StreetLayout: Equatable, Sendable {
    public let footprint: Bounds
    public let buildings: [Bounds]
    public let interiors: [Int: StreetInterior]
    public let pedestrianObstacles: [Bounds]
    public let playerStart: SIMD2<Float>
    public let carStart: SIMD2<Float>
    public let goal: SIMD2<Float>

    public init(footprint: Bounds, buildings: [Bounds], playerStart: SIMD2<Float>,
                carStart: SIMD2<Float>, goal: SIMD2<Float>, interiors: [Int: StreetInterior] = [:]) {
        self.footprint = footprint
        self.buildings = buildings
        let rooms = interiors.filter { buildings.indices.contains($0.key) && buildings[$0.key] == $0.value.bounds }
        self.interiors = rooms
        pedestrianObstacles = buildings.enumerated().flatMap { index, building in
            rooms[index]?.walls ?? [building]
        }
        self.playerStart = playerStart
        self.carStart = carStart
        self.goal = goal
    }

    public static let testStreet = StreetLayout(
        footprint: Bounds([-25, -44], [25, 16]),
        buildings: [Bounds([-23, -37], [-9, -22]), Bounds([-22, -17], [-9, -5]),
                    Bounds([-23, 1], [-10, 12]), Bounds([9, -40], [23, -26]),
                    Bounds([9, -20], [22, -7]), Bounds([10, 0], [23, 12])],
        playerStart: [1, 7], carStart: [1, 2], goal: [1, -32]
    )
}

public struct StreetSimulation: Sendable {
    public static let fixedStep = 1.0 / 60.0
    private static let maximumFrameDelta = 0.10
    private var remainder: Double = 0
    private var interactWasDown = false
    private var pendingInteract = false
    public let layout: StreetLayout
    public private(set) var snapshot: SceneSnapshot

    public init(layout: StreetLayout = .testStreet) {
        self.layout = layout
        snapshot = SceneSnapshot(player: Pose(position: layout.playerStart), car: Pose(position: layout.carStart),
                                 driving: false, speed: 0, goalReached: false)
    }

    /// Fixed simulation rate; excessive elapsed time is dropped rather than replaying an unbounded backlog.
    public mutating func advance(elapsed: Double, controls: Controls) {
        guard elapsed.isFinite, elapsed >= 0 else { return }
        pendingInteract = pendingInteract || (controls.interact && !interactWasDown)
        interactWasDown = controls.interact
        remainder += min(elapsed, Self.maximumFrameDelta)
        var steps = 0
        while remainder >= Self.fixedStep, steps < 6 {
            step(controls: controls, interact: pendingInteract)
            pendingInteract = false
            remainder -= Self.fixedStep
            steps += 1
        }
    }

    private mutating func step(controls: Controls, interact: Bool) {
        let dt = Float(Self.fixedStep)
        let throttle = Self.axis(controls.throttle)
        let steer = Self.axis(controls.steer)
        if interact {
            if snapshot.driving, abs(snapshot.speed) < 0.7 {
                let forward = snapshot.car.forward
                let side = SIMD2<Float>(-forward.y, forward.x)
                let exits = [snapshot.car.position + side * 1.9, snapshot.car.position - side * 1.9]
                if let exit = exits.first(where: { isWalkable($0, radius: 0.35) }) {
                    snapshot.player = Pose(position: exit, heading: snapshot.car.heading)
                    snapshot.driving = false
                    snapshot.speed = 0
                }
            } else if !snapshot.driving,
                      simd_distance(snapshot.player.position, snapshot.car.position) < 2.7 {
                snapshot.driving = true
            }
        }
        if snapshot.driving {
            let target: Float = throttle * (throttle < 0 ? 5 : 20)
            let acceleration: Float = throttle == 0 ? 10 : 6
            snapshot.speed += min(max(target - snapshot.speed, -acceleration * dt), acceleration * dt)
            if abs(snapshot.speed) > 0.05 {
                snapshot.car.heading = Self.angle(snapshot.car.heading + steer * dt * 1.65 * (snapshot.speed < 0 ? -1 : 1))
            }
            let proposed = snapshot.car.position + snapshot.car.forward * snapshot.speed * dt
            let moved = move(snapshot.car.position, towards: proposed, radius: 2.35)
            if simd_distance(moved, proposed) > 0.001 { snapshot.speed *= 0.4 }
            snapshot.car.position = moved
            if simd_distance(moved, layout.goal) < 3 { snapshot.goalReached = true }
        } else {
            snapshot.player.heading = Self.angle(snapshot.player.heading + steer * dt * 2.1)
            let proposed = snapshot.player.position + snapshot.player.forward * throttle * 3.3 * dt
            let moved = move(snapshot.player.position, towards: proposed, radius: 0.35)
            let offset = moved - snapshot.car.position
            let forward = snapshot.car.forward
            let side = SIMD2<Float>(-forward.y, forward.x)
            if abs(simd_dot(offset, forward)) > 2.38 || abs(simd_dot(offset, side)) > 1.22 {
                snapshot.player.position = moved
            }
        }
    }

    private static func axis(_ value: Float) -> Float {
        value.isFinite ? min(max(value, -1), 1) : 0
    }

    private static func angle(_ value: Float) -> Float {
        value.remainder(dividingBy: .pi * 2)
    }

    private func isWalkable(_ p: SIMD2<Float>, radius: Float) -> Bool {
        layout.footprint.contains(p, margin: -radius)
            && !(snapshot.driving ? layout.buildings : layout.pedestrianObstacles).contains { $0.contains(p, margin: radius) }
    }

    private func move(_ start: SIMD2<Float>, towards goal: SIMD2<Float>, radius: Float) -> SIMD2<Float> {
        let bounded = layout.footprint.clamp(goal, margin: radius)
        var result = start
        let x = SIMD2<Float>(bounded.x, result.y)
        if isWalkable(x, radius: radius) { result.x = x.x }
        let z = SIMD2<Float>(result.x, bounded.y)
        if isWalkable(z, radius: radius) { result.y = z.y }
        return result
    }
}
