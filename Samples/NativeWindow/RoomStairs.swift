import AegisCore
import AegisMetal
import AegisPhysics
import simd

extension RoomRoute {
    /// Exercise the public navigation and controller contracts on the cooked
    /// floor. Treads are collision fixtures, not added to the rendered room.
    static func checkStairs(floor: [SIMD3<Float>], indices: [UInt32]) throws {
        let room = try interior(false)
        let levels = (0...4).map { Float($0) * 0.1875 }
        func grid(_ revision: UInt64, limit: Float) throws -> NPCNavigationGrid {
            guard let map = NPCNavigationGrid(revision: revision, width: levels.count, height: 1,
                origin: [-2, 0], spacing: 1, clearance: 0.3, obstacles: room.walls, blockers: [],
                treads: levels.map { .init(floor: $0, ceiling: 3) }, actorHeight: 1.7, maximumStep: limit)
            else { throw RenderError.resources }
            return map
        }
        let restricted = try grid(1, limit: 0.125)
        let open = try grid(2, limit: 0.25)
        let bottom = NPCDecision.Cell.zero, top = NPCDecision.Cell(4, 0)
        func run() throws -> [PhysicsCharacterState] {
            let world = try PhysicsWorld(maxBodies: 10)
            try walls(room, world: world, offset: .zero)
            _ = try world.createStaticMesh(position: .zero, vertices: floor, indices: indices)
            for i in 1...4 {
                let h = levels[i] / 2
                _ = try world.createBox(position: [Float(i - 2), h, 0], halfExtent: [0.5, h, 0.5], motion: .stationary)
            }
            let actor = try world.createCapsuleCharacter(feet: [-2, 0, 0], radius: 0.3,
                                                        cylinderHalfHeight: 0.5, stepHeight: 0.25)
            try world.setCharacterFloorSnap(0.25, for: actor)
            guard var mind = NPCDecision(memoryCapacity: 1, memoryTicks: 1000, sightRadius: 5, cosHalfFOV: 0)
            else { throw RenderError.resources }
            var frames = [PhysicsCharacterState]()
            var current = bottom
            func route(_ map: NPCNavigationGrid, tick: UInt64, cue: NPCDecision.Cell?) throws -> NPCDecision.Route {
                let events = cue.map { [NPCDecision.Stimulus(id: 1, cell: $0, visible: false,
                                                             hearingRadius: 5, strength: 1)] } ?? []
                return try mind.advance(tick: tick,
                    observer: current, facing: [1, 0], stimuli: events, grid: map, routeExpansionBudget: 5,
                    hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 }).route
            }
            guard try route(restricted, tick: 0, cue: top) == .unreachable else {
                throw RenderError.badCommand("Short step allowance crossed the stairs")
            }
            for goal in [top, bottom] {
                guard case let .path(path) = try route(open, tick: UInt64(frames.count + 1),
                                                       cue: goal == bottom ? bottom : nil),
                      path.count == 5, path.first == current, path.last == goal else {
                    throw RenderError.badCommand("Missing stair route")
                }
                for cell in path.dropFirst() {
                    guard let target = open.footPosition(at: cell) else { throw RenderError.resources }
                    for _ in 0..<90 {
                        let position = try world.characterState(of: actor).transform.position
                        let speed = max(-1.5, min(1.5, (target.x - position.x) * 60))
                        try world.step(seconds: 1 / 60, moving: actor, horizontalVelocity: [speed, 0, 0],
                                       headingRadians: goal == top ? .pi / 2 : -.pi / 2)
                        let state = try world.characterState(of: actor)
                        frames.append(state)
                        let error = state.transform.position - target
                        if state.groundState == .onGround, abs(error.y) <= 0.035,
                           simd_length(SIMD2(error.x, error.z)) <= 0.01 {
                            current = cell
                            break
                        }
                    }
                    guard current == cell else { throw RenderError.badCommand("Missed grounded stair waypoint") }
                }
            }
            return frames
        }
        let reference = try run()
        guard try run() == reference else { throw RenderError.badCommand("Stair replay diverged") }
        print("Room stairs 8 grounded arrivals, short step refused, remembered route recovered, \(reference.count) matched ticks")
    }
}
