import AegisPhysics
import simd
import XCTest

final class RagdollTests: XCTestCase {
    func testJointKeepsBodiesTogetherAndProtectsLifecycle() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let a = try world.createSphere(position: [0, 0, 0], radius: 0.2, motion: .dynamic)
        let b = try world.createSphere(position: [0.8, 0, 0], radius: 0.2, motion: .dynamic)
        let joint = try world.createJoint(a, b, anchor: [0.4, 0, 0], twistAxis: [1, 0, 0],
                                          planeAxis: [0, 1, 0], swingRadians: 0.6,
                                          twistMinimum: -0.3, twistMaximum: 0.3)
        XCTAssertThrowsError(try world.remove(a))
        XCTAssertThrowsError(try world.clone())
        try world.applyImpulse([0, 1, 0], to: b)
        for _ in 0..<120 { try world.step(seconds: 1 / 60) }
        let distance = simd_distance(try world.transform(of: a).position, try world.transform(of: b).position)
        XCTAssertLessThan(distance, 1.1)
        XCTAssertGreaterThan(distance, 0.4)
        try world.remove(joint)
        XCTAssertThrowsError(try world.remove(joint))
        let (_, cloned) = try world.clone()
        XCTAssertNotNil(cloned[a])
        try world.remove(a)
        try world.remove(b)
    }

    func testJointCapacityRefusalLeavesWorldUsableForRetry() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let a = try world.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
        let b = try world.createSphere(position: [1, 0, 0], radius: 0.2, motion: .dynamic)
        func connect() throws -> PhysicsJoint {
            try world.createJoint(a, b, anchor: [0.5, 0, 0], twistAxis: [1, 0, 0], planeAxis: [0, 1, 0],
                                  swingRadians: 0.5, twistMinimum: -0.5, twistMaximum: 0.5)
        }
        var joints = try (0..<64).map { _ in try connect() }
        XCTAssertThrowsError(try connect()) { XCTAssertEqual($0 as? PhysicsError, .capacityReached) }
        try world.remove(joints.removeLast())
        joints.append(try connect())
        try world.step(seconds: 1 / 60)
        for joint in joints { try world.remove(joint) }
        try world.remove(a)
        try world.remove(b)
    }

    func testJointRejectsInvalidAxesAndForeignBodies() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let other = try PhysicsWorld(maxBodies: 1)
        let a = try world.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
        let b = try other.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
        XCTAssertThrowsError(try world.createJoint(a, b, anchor: .zero, twistAxis: [1, 0, 0],
                                                   planeAxis: [0, 1, 0], swingRadians: 1,
                                                   twistMinimum: -1, twistMaximum: 1))
        XCTAssertThrowsError(try world.createJoint(a, a, anchor: .zero, twistAxis: [1, 0, 0],
                                                   planeAxis: [1, 0, 0], swingRadians: 1,
                                                   twistMinimum: -1, twistMaximum: 1))
    }

    func testWorldPoseBlendAndValidation() throws {
        let a = try XCTUnwrap(RagdollBonePose(position: .zero, rotation: [0, 0, 0, 1]))
        let b = try XCTUnwrap(RagdollBonePose(position: [2, 0, 0], rotation: [0, 1, 0, 0]))
        let mid = try XCTUnwrap(RagdollPose.blend(animation: [a], physics: [b], weight: 0.5)?.first)
        XCTAssertEqual(mid.position.x, 1, accuracy: 0.0001)
        XCTAssertEqual(abs(mid.rotation.y), sqrt(0.5), accuracy: 0.0001)
        XCTAssertNil(RagdollPose.blend(animation: [a], physics: [], weight: 0.5))
        XCTAssertNil(RagdollPose.blend(animation: [a], physics: [b], weight: .nan))
        XCTAssertNil(RagdollBonePose(position: .zero, rotation: .zero))
    }
}

extension RagdollTests {
    func testCollisionChainSuppressesOnlyMembersAndRestoresCollision() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let a = try world.createSphere(position: [0, 0, 0], radius: 0.5, motion: .dynamic)
        let b = try world.createSphere(position: [0.6, 0, 0], radius: 0.5, motion: .dynamic)
        let chain = try world.createCollisionChain([a, b])
        XCTAssertThrowsError(try world.createCollisionChain([a, b]))
        XCTAssertThrowsError(try world.remove(a))
        XCTAssertThrowsError(try world.clone())
        for _ in 0..<20 { try world.step(seconds: 1 / 60) }
        XCTAssertEqual(try world.transform(of: b).position.x, 0.6, accuracy: 0.01)
        try world.remove(chain)
        XCTAssertThrowsError(try world.remove(chain))
        for _ in 0..<60 { try world.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(simd_distance(try world.transform(of: a).position,
                                            try world.transform(of: b).position), 0.9)
        try world.remove(a)
        try world.remove(b)
    }

    func testSkeletonTransitionsLocalPoseAndCleanup() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        let a = try world.createSphere(position: [1, 0, 0], radius: 0.2, motion: .dynamic)
        let b = try world.createSphere(position: [1.8, 0, 0], radius: 0.2, motion: .dynamic)
        let joint = RagdollJointDefinition(parent: 0, anchor: [1.4, 0, 0],
            twistAxis: [1, 0, 0], planeAxis: [0, 1, 0], swingRadians: 0.5,
            twistMinimum: -0.3, twistMaximum: 0.3)
        let skeleton = try RagdollSkeleton(world: world, bodies: [a, b], joints: [joint])
        let animation = [
            try XCTUnwrap(RagdollBonePose(position: [2, 0, 0], rotation: [0, 0, 0, 1])),
            try XCTUnwrap(RagdollBonePose(position: [3, 0, 0], rotation: [0, 0, 0, 1]))
        ]
        let animated = try skeleton.blendedLocalPose(animationWorld: animation)
        XCTAssertEqual(animated[0].position.x, 2, accuracy: 0.0001)
        XCTAssertEqual(animated[1].position.x, 1, accuracy: 0.0001)
        XCTAssertEqual(try skeleton.advanceBlend(target: 1, seconds: 0.1, ratePerSecond: 5), 0.5, accuracy: 0.0001)
        let blended = try skeleton.blendedLocalPose(animationWorld: animation)
        XCTAssertEqual(blended[0].position.x, 1.5, accuracy: 0.0001)
        XCTAssertEqual(blended[1].position.x, 0.9, accuracy: 0.0001)
        XCTAssertThrowsError(try skeleton.advanceBlend(target: 1, seconds: .infinity, ratePerSecond: 1))
        try skeleton.close()
        try skeleton.close()
        XCTAssertThrowsError(try skeleton.blendedLocalPose(animationWorld: animation))
        try world.remove(a)
        try world.remove(b)
    }

    func testFailedSkeletonSetupRestoresCollisionMembership() throws {
        let world = try PhysicsWorld(maxBodies: 2)
        let a = try world.createSphere(position: .zero, radius: 0.2, motion: .dynamic)
        let b = try world.createSphere(position: [1, 0, 0], radius: 0.2, motion: .dynamic)
        let bad = RagdollJointDefinition(parent: 0, anchor: .zero, twistAxis: [1, 0, 0],
            planeAxis: [1, 0, 0], swingRadians: 1, twistMinimum: -1, twistMaximum: 1)
        XCTAssertThrowsError(try RagdollSkeleton(world: world, bodies: [a, b], joints: [bad]))
        let chain = try world.createCollisionChain([a, b])
        try world.remove(chain)
    }
}
