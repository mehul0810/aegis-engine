import AegisCore
import AegisMetal
import AegisPhysics
import simd

extension RoomRoute {
    private struct DecisionFrame: Equatable {
        let report: NPCDecisionBatch.Report
        let walker, peer: PhysicsCharacterState
    }

    static func checkRoomDecisions(floor: [SIMD3<Float>], indices: [UInt32]) throws {
        func cook(_ faces: [UInt32]) throws -> NavigationFloor {
            guard let result = NavigationFloor(vertices: floor, indices: faces, ceiling: 3,
                width: 5, height: 6, origin: [-2, 0], spacing: 1) else {
                throw RenderError.badCommand("Invalid navigation floor")
            }
            return result
        }
        let partial = try cook(Array(indices.prefix(3)))
        guard let broken = NPCNavigationGrid(revision: 0, floor: partial, actorHeight: 1.7,
            clearance: 0.3, obstacles: [], blockers: []),
              [NPCDecision.Cell.zero, [4, 0], [0, 5], [4, 5]].contains(where: { broken.footPosition(at: $0) == nil })
        else { throw RenderError.badCommand("Missing triangle still supported the whole grid") }
        let navigation = try cook(indices)
        let reference = try decisionRun(floor: floor, indices: indices, navigation: navigation, retry: false)
        let replay = try decisionRun(floor: floor, indices: indices, navigation: navigation, retry: true)
        guard reference == replay else { throw RenderError.badCommand("Room decision replay diverged") }
        print("Room NPC \(reference.count) matched ticks, hearing, wall and peer occlusion, unreachable goal recovered, occupied crossing detour, grid reload, two refusals recovered, missing floor face detected")
    }

    private static func decisionRun(floor: [SIMD3<Float>], indices: [UInt32],
                                    navigation: NavigationFloor, retry: Bool) throws -> [DecisionFrame] {
        typealias Cell = NPCDecision.Cell
        let room = try interior(false)
        let world = try PhysicsWorld(maxBodies: 7)
        try walls(room, world: world, offset: .zero)
        _ = try world.createStaticMesh(position: .zero, vertices: floor, indices: indices)
        func point(_ cell: Cell) -> SIMD2<Float> { [Float(cell.x - 2), Float(cell.y)] }
        func planar(_ state: PhysicsCharacterState) -> SIMD2<Float> {
            let p = state.transform.position
            return [p.x, p.z]
        }
        func grid(_ revision: UInt64, blockers: [Cell]) -> NPCNavigationGrid? {
            NPCNavigationGrid(revision: revision, floor: navigation, actorHeight: 1.7,
                              clearance: 0.3, obstacles: room.walls, blockers: blockers)
        }
        let goal: Cell = [2, 0], crossing: Cell = [2, 1]
        guard let open = grid(1, blockers: []), let occupied = grid(2, blockers: [crossing]),
              let mind = NPCDecision(memoryCapacity: 2, memoryTicks: 240, sightRadius: 8, cosHalfFOV: -1)
        else { throw RenderError.resources }
        let walker = try world.createCapsuleCharacter(feet: [2, 0, 5], radius: 0.3, cylinderHalfHeight: 0.5)
        let peer = try world.createCapsuleCharacter(feet: [-1, 0, 1], radius: 0.3, cylinderHalfHeight: 0.5)
        var actors: [UInt64: NPCDecision] = [1: mind, 2: mind]
        var batch = NPCDecisionBatch(precheckReachability: true)
        var cells: [Cell] = [[4, 5], [1, 1]]
        var frames = [DecisionFrame]()
        var crossingStarted = false, unloaded = false, lostSight = false, detoured = false
        var lostExterior = false
        let grant = PhysicsWorld.characterStepScratchBoundBytes
        for tick: UInt64 in 0..<240 {
            let a = try world.characterState(of: walker), b = try world.characterState(of: peer)
            let start = !crossingStarted && cells[0] == [2, 4]
            let blocked = crossingStarted || start
            let suspend = !unloaded && cells[0] == [2, 3]
            let grid = suspend ? nil : (blocked ? occupied : open)
            let origin = a.transform.position + SIMD3<Float>(0, 1.4, 0)
            // The stationary ray excludes virtual controllers. At eye height the
            // upright peer casts a 0.3 m disc onto the horizontal segment.
            let ray = point(goal) - planar(a)
            guard simd_length_squared(ray) > 0.000001 else {
                throw RenderError.badCommand("Reached goal without completing navigation checks")
            }
            let t = max(0, min(1, simd_dot(planar(b) - planar(a), ray) / simd_length_squared(ray)))
            let obscured = simd_distance(planar(a) + ray * t, planar(b)) <= 0.3
            let clear = try world.raycast(from: origin, displacement: [ray.x, 0, ray.y],
                                          filter: .stationary) == nil && !obscured
            let call = NPCDecision.Stimulus(id: 10, cell: goal, visible: true,
                                             hearingRadius: tick == 0 ? 6 : 0, strength: 1)
            let exterior = NPCDecision.Stimulus(id: 12, cell: [4, 4], visible: true,
                                                 hearingRadius: 0, strength: 0.25)
            let outside = point(exterior.cell) - planar(a)
            let wall = try world.raycast(from: origin, displacement: [outside.x, 0, outside.y],
                                         filter: .stationary) != nil
            let cue = NPCDecision.Stimulus(id: 11, cell: crossing, visible: false, hearingRadius: 2, strength: 1)

            func move(_ decision: NPCDecision.Result?, _ character: PhysicsCharacter,
                      _ state: PhysicsCharacterState, _ other: PhysicsCharacterState, _ otherID: UInt64) throws -> PhysicsCharacterInput {
                var velocity = SIMD2<Float>.zero
                if case let .path(path) = decision?.route, let next = path.dropFirst().first {
                    let delta = point(next) - planar(state)
                    let neighbor = NPCLocalAvoidance.Neighbor(id: otherID, position: SIMD2<Double>(planar(other)),
                        velocity: [Double(other.velocity.x), Double(other.velocity.z)], radius: 0.3)
                    let choice = try NPCLocalAvoidance.choose(position: SIMD2<Double>(planar(state)),
                        preferred: SIMD2<Double>(delta * 60), radius: 0.3, maxSpeed: 3, horizon: 0.1, neighbors: [neighbor])
                    if case .velocity(let v) = choice { velocity = SIMD2<Float>(v) }
                }
                return PhysicsCharacterInput(character: character, horizontalVelocity: [velocity.x, 0, velocity.y],
                                             headingRadians: 0)
            }

            func advance(_ bytes: Int) throws -> NPCDecisionBatch.Report {
                try batch.advance(tick: tick, actors: &actors, maximumSearches: 2, maximumExpansions: 30,
                    input: { id in
                        if id == 1 { return .init(observer: cells[0], facing: [0, -1], stimuli: [call, exterior], grid: grid) }
                        // The peer hears the cue once. Its goal is off limits until
                        // the reservation transfers, then it acts on memory.
                        return .init(observer: cells[1], facing: [1, 0], stimuli: tick == 0 ? [cue] : [],
                                     grid: blocked ? open : occupied)
                    }, hasLineOfSight: { _, _, target in target == goal ? clear : !wall },
                    utility: { _, observation, _ in observation.strength },
                    applying: { report in
                        let inputs = try [move(report.decisions[1], walker, a, b, 2),
                                          move(report.decisions[2], peer, b, a, 1)]
                        try world.step(seconds: 1 / 60, moving: inputs, scratchBudgetBytes: bytes)
                    })
            }
            if retry && (tick == 0 || start) {
                let knowledge = actors.mapValues { $0.knowledge(in: 1) }
                do {
                    _ = try advance(grant - 1)
                    throw RenderError.badCommand("Unexpected NPC tick admission")
                } catch PhysicsError.capacityReached { }
                guard actors.mapValues({ $0.knowledge(in: 1) }) == knowledge,
                      try world.characterState(of: walker) == a, try world.characterState(of: peer) == b
                else { throw RenderError.badCommand("Partial NPC tick") }
            }
            let report = try advance(grant)
            let frame = try DecisionFrame(report: report, walker: world.characterState(of: walker),
                                          peer: world.characterState(of: peer))
            frames.append(frame)
            guard let decision = report.decisions[1], tick != 0 || decision.attention?.sense == .hearing,
                  simd_distance(planar(frame.walker), planar(frame.peer)) >= 0.6 else {
                throw RenderError.badCommand("NPC perception or clearance at \(tick)")
            }
            if suspend {
                guard decision.route == .unavailable, planar(frame.walker) == planar(a) else {
                    throw RenderError.badCommand("Stale route during unload")
                }
                unloaded = true
            }
            if tick == 0 {
                guard report.searches == 1, case .path(let original) = decision.route, original.contains(crossing),
                      report.decisions[2]?.route == .unreachable else {
                    throw RenderError.badCommand("Expected initial route through crossing")
                }
            }
            if start {
                guard case .path(let replacement) = decision.route, !replacement.contains(crossing),
                      report.decisions[2]?.attention?.sense == .hearing,
                      report.decisions[2]?.attention?.observedAt == 0,
                      report.decisions[2]?.route == .path([[1, 1], crossing]) else {
                    throw RenderError.badCommand("Crossing reservation did not replan")
                }
            }
            if obscured, let memory = decision.attention, memory.sense == .sight {
                guard memory.observedAt < tick else { throw RenderError.badCommand("Saw through peer") }
                lostSight = true
            }
            guard let seen = actors[1]?.knowledge(in: 1)?.observations.first(where: { $0.id == exterior.id }),
                  seen.sense == .sight, wall ? seen.observedAt < tick : seen.observedAt == tick else {
                throw RenderError.badCommand("Exterior sight memory disagrees with wall ray")
            }
            lostExterior = lostExterior || wall
            crossingStarted = blocked
            // Only actual arrivals advance the observer, never requested velocities.
            for (index, state) in [frame.walker, frame.peer].enumerated() {
                let p = planar(state)
                let cell = Cell(Int(p.x.rounded()) + 2, Int(p.y.rounded()))
                if simd_distance(point(cell), p) < 0.001 { cells[index] = cell }
            }
            let occupiedNow = simd_distance(planar(frame.peer), point(crossing)) < 0.001
            if occupiedNow && abs(planar(frame.walker).y - 1) < 0.001 &&
                abs(planar(frame.walker).x) >= 0.999 { detoured = true }
            if occupiedNow && simd_distance(planar(frame.walker), point(goal)) < 0.001 &&
                unloaded && lostSight && lostExterior && detoured { return frames }
        }
        throw RenderError.badCommand("NPC route incomplete at \(cells)")
    }
}
