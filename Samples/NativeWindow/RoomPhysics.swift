import AegisCore
import AegisMetal
import AegisPhysics
import simd

extension RoomRoute {
    func physics(_ mesh: SceneMesh) async throws {
        // Cook only the upward triangles of the authored floor submesh.
        let slab = mesh.indices[mesh.submeshes[2].indexRange]
        guard slab.count.isMultiple(of: 3) else { throw RenderError.badCommand("Incomplete floor face") }
        var indices = [UInt16]()
        for i in stride(from: slab.startIndex, to: slab.endIndex, by: 3) {
            let face = slab[i..<(i + 3)]
            if face.allSatisfy({ mesh.vertices[Int($0)].normal.y == 1 }) {
                indices.append(contentsOf: face)
            }
        }
        guard indices.count == 6 else { throw RenderError.badCommand("Missing floor") }
        // Keep the shared diagonal indexed so the solver sees an internal
        // edge. Expanding to six independent vertices creates a false ridge.
        var corners = [UInt16]()
        let floorIndices = indices.map { index -> UInt32 in
            if let existing = corners.firstIndex(of: index) { return UInt32(existing) }
            corners.append(index)
            return UInt32(corners.count - 1)
        }
        guard corners.count == 4 else { throw RenderError.badCommand("Disconnected room floor") }
        let floor = corners.map { mesh.vertices[Int($0)].position }
        var reference: [PhysicsCharacterState] = []
        let grant = PhysicsWorld.characterMoveScratchBoundBytes
        let tickGrant = PhysicsWorld.characterStepScratchBoundBytes
        enum Pass { case baseline, movementRetry, combinedRetry, pairRetry }
        for pass in [Pass.baseline, .movementRetry, .combinedRetry, .pairRetry] {
            let refuse = pass != .baseline
            let bytes = pass == .combinedRetry || pass == .pairRetry ? tickGrant : grant
            let world = try PhysicsWorld(maxBodies: 7)
            try Self.walls(Self.interior(false), world: world, offset: .zero)
            _ = try world.createStaticMesh(position: .zero, vertices: floor, indices: floorIndices)
            let actor = try world.createCapsuleCharacter(feet: [0, 0.01, 5], radius: 0.3, cylinderHalfHeight: 0.5)
            let peer = pass == .pairRetry
                ? try world.createCapsuleCharacter(feet: [0, 0.01, 6], radius: 0.3, cylinderHalfHeight: 0.5)
                : nil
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
                    if let peer {
                        try world.step(seconds: 1 / 60, moving: [
                            PhysicsCharacterInput(character: peer, horizontalVelocity: velocity, headingRadians: 0),
                            PhysicsCharacterInput(character: actor, horizontalVelocity: velocity, headingRadians: 0)
                        ], scratchBudgetBytes: bytes)
                    } else if pass == .combinedRetry {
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
                let peerBefore = try peer.map { try world.characterState(of: $0) }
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
                        let detail = try Self.denseFloorPatch(world, at: (peerBefore ?? before).transform.position)
                        do {
                            try advance(bytes)
                            throw RenderError.badCommand("Unexpected dense floor admission")
                        } catch PhysicsError.capacityReached { }
                        guard clock == pending, try world.characterState(of: actor) == before,
                              try peer.map({ try world.characterState(of: $0) }) == peerBefore else {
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
                          try peer.map({ try world.characterState(of: $0) }) == peerBefore,
                          world.peakScratchBytes == peak else {
                        throw RenderError.badCommand("Refused capsule input mutated the world")
                    }
                }
                try advance(bytes)
                let state = try world.characterState(of: actor)
                let p = state.transform.position
                if let peer {
                    let follower = try world.characterState(of: peer)
                    let gap = follower.transform.position - p
                    guard simd_length(gap - SIMD3<Float>(0, 0, 1)) < 0.001,
                          follower.groundState == state.groundState else {
                        throw RenderError.badCommand("Capsule pair diverged at tick \(tick): \(state), \(follower)")
                    }
                }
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
        print("Room pair 120 matched ticks, one metre spacing within 1 mm, second capsule refusal recovered")
        try Self.checkRoomDecisions(floor: floor, indices: floorIndices)
        try Self.checkStairs(floor: floor, indices: floorIndices)
        try Self.checkRamp()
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
