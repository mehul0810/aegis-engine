import AegisPhysics
import simd
import XCTest

final class PhysicsCompoundTests: XCTestCase {
    private let parts: [PhysicsCompoundPart] = [
        .box(offset: [-2, 0, 0], halfExtent: [0.25, 1, 0.5], rotation: [0, 0, 0.7071068, 0.7071068]),
        .sphere(offset: [2, 0, 0], radius: 0.5)
    ]

    func testChildAndParentRotationGapCloneAndRemoval() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createCompound(position: [1, 0, 0], parts: parts, motion: .stationary,
                                            rotation: [0, 1, 0, 0])
        func hit(_ world: PhysicsWorld, _ x: Float) throws -> PhysicsRayHit? {
            try world.raycast(from: [x, 2, 0], displacement: [0, -4, 0])
        }
        let box = try XCTUnwrap(hit(world, 3.6))
        XCTAssertEqual(box.body, body)
        XCTAssertEqual(box.distance, 1.75, accuracy: 0.001)
        XCTAssertEqual(box.normal.y, 1, accuracy: 0.001)
        let sphere = try XCTUnwrap(hit(world, -1))
        XCTAssertEqual(sphere.body, body)
        XCTAssertEqual(sphere.distance, 1.5, accuracy: 0.001)
        XCTAssertNil(try hit(world, 1))
        let (clone, mapping) = try world.clone()
        try world.remove(body)
        XCTAssertNil(try hit(world, -1))
        XCTAssertNil(try hit(world, 3.6))
        let copied = try XCTUnwrap(mapping[body])
        XCTAssertEqual(try hit(clone, -1)?.body, copied)
        XCTAssertEqual(try hit(clone, 3.6)?.body, copied)
        XCTAssertNil(try hit(clone, 1))
    }

    func testAsymmetricBodyTranslatesAndClonesInFlight() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createCompound(position: [1, 2, 3], parts: parts, motion: .dynamic, mass: 2)
        XCTAssertEqual(try world.transform(of: body).position.x, 1, accuracy: 0.0001)
        try world.step(seconds: 0.01, applyingImpulse: [2, 0, 0], to: body)
        let (clone, mapping) = try world.clone()
        let copy = try XCTUnwrap(mapping[body])
        for _ in 0..<9 {
            try world.step(seconds: 0.01)
            try clone.step(seconds: 0.01)
        }
        let pose = try world.transform(of: body)
        XCTAssertEqual(pose.position.x, 1.1, accuracy: 0.001)
        XCTAssertEqual(try clone.transform(of: copy), pose)
    }

    func testPointImpulseRotatesAroundOffsetCenterOfMass() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createCompound(position: .zero, parts: [
            .sphere(offset: .zero, radius: 0.25),
            .sphere(offset: [2, 0, 0], radius: 0.25)
        ], motion: .dynamic, mass: 2)
        try world.applyImpulse([0, 2, 0], at: .zero, to: body)
        for _ in 0..<10 { try world.step(seconds: 0.01) }
        let pose = try world.transform(of: body)
        let q = pose.rotation
        // Equal-volume spheres put the center one metre along local X.
        XCTAssertLessThan(q.z * q.w, -0.01)
        XCTAssertEqual(pose.position.x + 1 - 2 * q.z * q.z, 1, accuracy: 0.001)
        XCTAssertEqual(pose.position.y + 2 * q.w * q.z, 0.1, accuracy: 0.001)
    }

    func testKinematicTargetMovesBothChildrenAfterRefusedTeleport() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createCompound(position: .zero, parts: parts, motion: .kinematic)
        XCTAssertThrowsError(try world.moveKinematic(body, to: [0, 0, 10], seconds: 0.02))
        XCTAssertEqual(try world.transform(of: body).position.z, 0)
        try world.moveKinematic(body, to: [0, 0, 1], seconds: 0.02)
        try world.step(seconds: 0.02)
        for x: Float in [-2, 2] {
            XCTAssertNil(try world.raycast(from: [x, 2, 0], displacement: [0, -4, 0]))
            XCTAssertEqual(try world.raycast(from: [x, 2, 1], displacement: [0, -4, 0])?.body, body)
        }
    }

    func testSensorIdentifiesBothChildrenUnderOneBody() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        try world.enableContactEvents()
        let sensor = try world.createCompound(position: .zero, parts: parts, motion: .queryOnly)
        for x: Float in [-2, 2] {
            _ = try world.createSphere(position: [x, 0.3, 0], radius: 0.2, motion: .dynamic)
        }
        try world.step(seconds: 0.01)
        let events = try world.drainContactEvents().events
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.isSensor && $0.phase == .began &&
            ($0.first == sensor || $0.second == sensor) })
        XCTAssertEqual(Set(events.map { $0.first == sensor ? $0.firstSubshape : $0.secondSubshape }).count, 2)
    }

    func testConstrainedPairsCrossSensorAndLandAfterRefusedTick() throws {
        func replay(refuse: Bool) throws -> [PhysicsTransform] {
            let world = try PhysicsWorld(maxBodies: 66, gravity: [0, -9.81, 0], scheduling: .serial)
            try world.enableContactEvents(capacity: 512)
            let slabs: [PhysicsCompoundPart] = [
                .box(offset: [-3, 0, 0], halfExtent: [3, 0.1, 6]),
                .box(offset: [3, 0, 0], halfExtent: [3, 0.1, 6])
            ]
            let floor = try world.createCompound(position: [0, -0.1, 0], parts: slabs, motion: .stationary)
            let sensor = try world.createCompound(position: [0, 1, 0], parts: slabs, motion: .queryOnly)
            let feet: [PhysicsCompoundPart] = [
                .sphere(offset: [0, 0, -0.2], radius: 0.15),
                .sphere(offset: [0, 0, 0.2], radius: 0.15)
            ]
            var bodies: [PhysicsBody] = []
            for index in 0..<32 {
                let anchor: SIMD3<Float> = [Float(index % 4) * 2 - 3, 2, Float(index / 4) - 3.5]
                let a = try world.createCompound(position: anchor - [0.4, 0, 0], parts: feet, motion: .dynamic)
                let b = try world.createBox(position: anchor + [0.4, 0, 0], halfExtent: [0.15, 0.15, 0.15],
                                            motion: .dynamic)
                _ = try world.createJoint(a, b, anchor: anchor, twistAxis: [1, 0, 0], planeAxis: [0, 1, 0],
                                          swingRadians: 0.6, twistMinimum: -0.3, twistMaximum: 0.3)
                bodies += [a, b]
            }
            var crossed = Set<PhysicsBody>(), landed = Set<PhysicsBody>()
            for tick in 0..<180 {
                if refuse && tick == 12 {
                    try world.setScratchWorkingLimit(bytes: 1)
                    XCTAssertThrowsError(try world.step(seconds: 1 / 60)) {
                        XCTAssertEqual($0 as? PhysicsError, .capacityReached)
                    }
                    XCTAssertTrue(try world.drainContactEvents().events.isEmpty)
                    try world.setScratchWorkingLimit(bytes: PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
                }
                try world.step(seconds: 1 / 60)
                let batch = try world.drainContactEvents()
                XCTAssertEqual(batch.discardedCount, 0)
                for event in batch.events where event.phase == .began {
                    XCTAssertEqual(event.step, UInt64(tick + 1))
                    if event.isSensor {
                        crossed.insert(event.first == sensor ? event.second : event.first)
                    } else if event.first == floor || event.second == floor {
                        landed.insert(event.first == floor ? event.second : event.first)
                    }
                }
            }
            XCTAssertEqual(crossed, Set(bodies))
            XCTAssertEqual(landed, Set(bodies))
            XCTAssertLessThanOrEqual(world.peakScratchBytes, PhysicsWorld.scratchAllocatorCapacityBytesPerWorld)
            let poses = try bodies.map { try world.transform(of: $0) }
            for i in stride(from: 0, to: poses.count, by: 2) {
                let a = poses[i].position, b = poses[i + 1].position
                XCTAssertEqual(simd_distance(a, b), 0.8, accuracy: 0.02)
                XCTAssertEqual(a.y, 0.15, accuracy: 0.02)
                XCTAssertEqual(b.y, 0.15, accuracy: 0.02)
            }
            return poses
        }
        let reference = try replay(refuse: false)
        XCTAssertEqual(try replay(refuse: true), reference)
    }

    func testInvalidChildrenAndCapacityLeaveSlotReusable() throws {
        let world = try PhysicsWorld(maxBodies: 1)
        let line = (0..<PhysicsWorld.maximumCompoundParts).map {
            PhysicsCompoundPart.sphere(offset: [Float($0), 0, 0], radius: 0.2)
        }
        let invalid: [[PhysicsCompoundPart]] = [
            [], [parts[0]], line + [parts[0]],
            [parts[0], .sphere(offset: [.nan, 0, 0], radius: 1)],
            [parts[0], .sphere(offset: .zero, radius: .infinity)],
            [parts[0], .box(offset: .zero, halfExtent: [1, 0, 1])],
            [parts[0], .box(offset: .zero, halfExtent: [1, 1, 1], rotation: .zero)]
        ]
        for children in invalid {
            XCTAssertThrowsError(try world.createCompound(position: .zero, parts: children, motion: .dynamic)) {
                XCTAssertEqual($0 as? PhysicsError, .invalidInput)
            }
        }
        let full = try world.createCompound(position: .zero, parts: line, motion: .stationary)
        XCTAssertThrowsError(try world.createCompound(position: .zero, parts: parts, motion: .dynamic)) {
            XCTAssertEqual($0 as? PhysicsError, .capacityReached)
        }
        try world.remove(full)
        _ = try world.createCompound(position: .zero, parts: parts, motion: .dynamic)
    }
}
