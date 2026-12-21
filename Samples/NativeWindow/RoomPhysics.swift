import AegisCore
import AegisMetal
import AegisPhysics
import simd

extension RoomRoute {
    func physics(_ mesh: SceneMesh) async throws {
        // Cook only the upward triangles of the authored floor submesh.
        let indices = mesh.indices[mesh.submeshes[2].indexRange].filter {
            mesh.vertices[Int($0)].normal.y == 1
        }
        guard indices.count == 6 else { throw RenderError.badCommand("Missing floor") }
        let floor = indices.map { mesh.vertices[Int($0)].position }
        var reference: [PhysicsCharacterState] = []
        let grant = PhysicsWorld.characterMoveScratchBoundBytes
        let tickGrant = PhysicsWorld.characterStepScratchBoundBytes
        enum Pass { case baseline, movementRetry, combinedRetry }
        for pass in [Pass.baseline, .movementRetry, .combinedRetry] {
            let refuse = pass != .baseline
            let bytes = pass == .combinedRetry ? tickGrant : grant
            let world = try PhysicsWorld(maxBodies: 7)
            try Self.walls(Self.interior(false), world: world, offset: .zero)
            _ = try world.createStaticMesh(position: .zero, vertices: floor, indices: [0, 1, 2, 3, 4, 5])
            let actor = try world.createCapsuleCharacter(feet: [0, 0.01, 5], radius: 0.3, cylinderHalfHeight: 0.5)
            func reserve() throws -> PhysicsBody {
                try world.createBox(position: [10, 1, 0], halfExtent: [0.2, 0.2, 0.2], motion: .stationary)
            }
            let spare = try reserve()
            var clock = FixedStepClock()
            for tick in 0..<120 {
                let velocity: SIMD3<Float> = [0, 0, tick < 60 ? -4 : 4]
                // Split elapsed time so premature clock commitment is observable.
                guard try host.runtime.advance(clock: &clock, elapsedSeconds: 1.0 / 120).fixedSteps == 0
                else { throw RenderError.resources }
                func advance(_ bytes: Int) throws {
                    var candidate = clock
                    guard try host.runtime.advance(clock: &candidate, elapsedSeconds: 1.0 / 120).fixedSteps == 1
                    else { throw RenderError.resources }
                    if pass == .combinedRetry {
                        try world.step(seconds: 1 / 60, moving: actor, horizontalVelocity: velocity,
                                       headingRadians: 0, scratchBudgetBytes: bytes)
                    } else {
                        try world.moveCharacter(actor, horizontalVelocity: velocity, headingRadians: 0,
                                                seconds: 1 / 60, scratchBudgetBytes: bytes)
                        try world.step(seconds: 1 / 60)
                    }
                    clock = candidate
                }
                let pending = clock
                if tick == 24 {
                    if refuse {
                        do {
                            _ = try reserve()
                            throw RenderError.badCommand("Unexpected body admission")
                        } catch PhysicsError.capacityReached { }
                    }
                    try world.remove(spare)
                    if refuse {
                        let before = try world.characterState(of: actor)
                        let detail = try Self.denseFloorPatch(world, at: before.transform.position)
                        do {
                            try advance(bytes)
                            throw RenderError.badCommand("Unexpected dense floor admission")
                        } catch PhysicsError.capacityReached { }
                        guard clock == pending, try world.characterState(of: actor) == before else {
                            throw RenderError.badCommand("Dense floor refusal changed capsule state")
                        }
                        try world.remove(detail)
                    }
                    _ = try reserve()
                }
                if refuse && (tick == 0 || tick == 60) {
                    let before = try world.characterState(of: actor)
                    let peak = world.peakScratchBytes
                    do {
                        try advance(bytes - 1)
                        throw RenderError.badCommand("Unexpected scratch admission in \(pass)")
                    } catch PhysicsError.capacityReached { }
                    guard clock == pending, try world.characterState(of: actor) == before,
                          world.peakScratchBytes == peak else {
                        throw RenderError.badCommand("Refused capsule input mutated the world")
                    }
                }
                try advance(bytes)
                let state = try world.characterState(of: actor)
                let p = state.transform.position
                guard abs(p.x) < 0.001, abs(p.y) < 0.05, tick < 5 || state.groundState == .onGround,
                      tick != 59 || p.z < 1.2, tick != 119 || p.z > 4.8 else {
                    throw RenderError.badCommand("Capsule traversal at \(tick), \(p)")
                }
                if refuse {
                    guard state == reference[tick] else { throw RenderError.badCommand("Lost physics step") }
                    if pass == .combinedRetry && [0, 24, 59, 90, 119].contains(tick) {
                        _ = try await draw(scene(distance: Double(p.z)), display: true)
                    }
                } else { reference.append(state) }
            }
        }
        print("Room capsule 120 matched ticks, eighth body refused before native allocation, two scratch refusals recovered at \(grant) bytes, dense floor refused and removed, two combined tick retries at \(tickGrant) bytes")
    }

    // A temporary fine collision mesh in the spare slot. Keep the original
    // cooked floor resident throughout refusal and recovery.
    private static func denseFloorPatch(_ world: PhysicsWorld, at position: SIMD3<Float>) throws -> PhysicsBody {
        var vertices: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for z in 0...12 {
            for x in 0...12 {
                vertices.append([Float(x - 6) * 0.02, 0, Float(z - 6) * 0.02])
                if x < 12 && z < 12 {
                    let i = UInt32(z * 13 + x)
                    indices += [i, i + 13, i + 1, i + 1, i + 13, i + 14]
                }
            }
        }
        return try world.createStaticMesh(position: position, vertices: vertices, indices: indices)
    }
}
