import AegisPhysics
import XCTest

final class PhysicsWorldTests: XCTestCase {
    func testBoxFallsRestsAndMovesWithImpulse() throws {
        let world = try PhysicsWorld(maxBodies: 4)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
        let box = try world.createBox(position: [0, 2, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        for _ in 0..<240 { try world.step(seconds: 1 / 60) }
        let atRest = try world.transform(of: box).position
        XCTAssertEqual(atRest.y, 0.5, accuracy: 0.08)
        try world.applyImpulse([2, 0, 0], to: box)
        for _ in 0..<30 { try world.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, atRest.x + 0.05)
    }

    func testClonePreservesContactStateAndHasIndependentHandles() throws {
        let world = try PhysicsWorld(maxBodies: 8)
        let floor = try world.createBox(position: [0, -0.5, 0], halfExtent: [5, 0.5, 5], motion: .stationary)
        let box = try world.createBox(position: [0, 0.5, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        for _ in 0..<90 { try world.step(seconds: 1 / 60) }
        let (copy, remap) = try world.clone()
        let cloneBox = try XCTUnwrap(remap[box])
        XCTAssertNotNil(remap[floor])
        XCTAssertThrowsError(try copy.transform(of: box))
        for _ in 0..<120 {
            try world.step(seconds: 1 / 60)
            try copy.step(seconds: 1 / 60)
            let left = try world.transform(of: box)
            let right = try copy.transform(of: cloneBox)
            XCTAssertEqual(left.position.x, right.position.x, accuracy: 0.0001)
            XCTAssertEqual(left.position.y, right.position.y, accuracy: 0.0001)
            XCTAssertEqual(left.position.z, right.position.z, accuracy: 0.0001)
        }
        try copy.applyImpulse([2, 0, 0], to: cloneBox)
        for _ in 0..<60 { try copy.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try copy.transform(of: cloneBox).position.x, 0.05)
        XCTAssertEqual(try world.transform(of: box).position.x, 0, accuracy: 0.01)
    }

    func testKinematicMotionPushesDynamicBox() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .kinematic)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        XCTAssertThrowsError(try world.moveKinematic(box, to: [1, 0, 0], seconds: 1 / 60))
        XCTAssertThrowsError(try world.moveKinematic(proxy, to: [100, 0, 0], seconds: 1 / 60))
        for i in 1...90 {
            try world.moveKinematic(proxy, to: [-2 + Float(i) / 60, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, 0.1)
    }

    func testSweepStopsAtDynamicBoxAndIgnoresOwnProxy() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .kinematic)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let hit = try XCTUnwrap(world.castDynamic(proxy, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.body, box)
        XCTAssertEqual(hit.fraction, 0.5, accuracy: 0.03)
        XCTAssertLessThan(hit.normal.x, -0.9)
        XCTAssertNil(try world.castDynamic(proxy, displacement: [-1, 0, 0]))
        XCTAssertThrowsError(try world.castDynamic(box, displacement: [1, 0, 0]))
        XCTAssertThrowsError(try world.applyImpulse([100_000, 0, 0], to: box))
    }

    func testCloneAfterBodyRemovalAndNativeIdReuse() throws {
        let world = try PhysicsWorld(maxBodies: 4, gravity: .zero)
        let removed = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let kept = try world.createBox(position: [3, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        try world.remove(removed)
        let replacement = try world.createBox(position: [6, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let (copy, remap) = try world.clone()
        XCTAssertNil(remap[removed])
        XCTAssertEqual(try copy.transform(of: XCTUnwrap(remap[kept])).position.x, 3, accuracy: 0.001)
        XCTAssertEqual(try copy.transform(of: XCTUnwrap(remap[replacement])).position.x, 6, accuracy: 0.001)
        XCTAssertThrowsError(try world.remove(removed))
    }

    func testLinearCastPreventsFastBoxTunneling() throws {
        let world = try PhysicsWorld(maxBodies: 2, gravity: .zero)
        _ = try world.createBox(position: [0, 0, 0], halfExtent: [0.05, 5, 5], motion: .stationary)
        let box = try world.createBox(position: [-2, 0, 0], halfExtent: [0.1, 0.1, 0.1], motion: .dynamic)
        try world.applyImpulse([100, 0, 0], to: box)
        try world.step(seconds: 0.05)
        XCTAssertLessThan(try world.transform(of: box).position.x, 0)
    }

    func testDenseWorldCloneAndStepStaysStable() throws {
        let world = try PhysicsWorld(maxBodies: 256)
        _ = try world.createBox(position: [0, -0.5, 0], halfExtent: [20, 0.5, 20], motion: .stationary)
        var boxes: [PhysicsBody] = []
        for index in 0..<255 {
            boxes.append(try world.createBox(
                position: [Float(index % 17) * 1.03 - 8, 0.5, Float(index / 17) * 1.03 - 7],
                halfExtent: [0.5, 0.5, 0.5], motion: .dynamic))
        }
        for _ in 0..<10 { try world.step(seconds: 1 / 60) }
        let start = ProcessInfo.processInfo.systemUptime
        let (copy, remap) = try world.clone()
        for _ in 0..<30 { try world.step(seconds: 1 / 60); try copy.step(seconds: 1 / 60) }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        for body in boxes {
            let a = try world.transform(of: body).position
            let b = try copy.transform(of: XCTUnwrap(remap[body])).position
            XCTAssertEqual(a.x, b.x, accuracy: 0.001)
            XCTAssertEqual(a.y, b.y, accuracy: 0.001)
            XCTAssertEqual(a.z, b.z, accuracy: 0.001)
        }
        print("Jolt 255-box clone and 60 steps wall time: \(elapsed)s")
    }

    func testQueryOnlyProxyDetectsBoxWithoutSolverForce() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-2, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let hit = try XCTUnwrap(world.castDynamic(proxy, displacement: [2, 0, 0]))
        XCTAssertEqual(hit.body, box)
        for i in 1...90 {
            try world.moveKinematic(proxy, to: [-2 + Float(i) / 60, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertEqual(try world.transform(of: box).position.x, 0, accuracy: 0.001)
        try world.applyImpulse([1, 0, 0], to: box)
        for _ in 0..<20 { try world.step(seconds: 1 / 60) }
        XCTAssertGreaterThan(try world.transform(of: box).position.x, 0.1)
        let (copy, remap) = try world.clone()
        let copiedProxy = try XCTUnwrap(remap[proxy])
        try copy.moveKinematic(copiedProxy, to: [-0.4, 0, 0], seconds: 1 / 60)
        try copy.step(seconds: 1 / 60)
    }

    func testQueryOnlyPushCannotDriveBoxThroughThinWall() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-1.1, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let box = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        _ = try world.createBox(position: [0.65, 0, 0], halfExtent: [0.05, 2, 2], motion: .stationary)
        for _ in 0..<240 {
            try world.applyImpulse([0.03, 0, 0], to: box)
            try world.moveKinematic(proxy, to: [-0.95, 0, 0], seconds: 1 / 60)
            try world.step(seconds: 1 / 60)
        }
        XCTAssertLessThan(try world.transform(of: box).position.x, 0.2)
    }

    func testQueryOverlapReportsOutwardNormalAndDepth() throws {
        let world = try PhysicsWorld(maxBodies: 3, gravity: .zero)
        let proxy = try world.createBox(position: [-0.8, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .queryOnly)
        let crate = try world.createBox(position: [0, 0, 0], halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let overlap = try XCTUnwrap(world.overlapDynamic(proxy))
        XCTAssertEqual(overlap.body, crate)
        XCTAssertEqual(overlap.depth, 0.2, accuracy: 0.02)
        XCTAssertLessThan(overlap.normal.x, -0.99)
        XCTAssertThrowsError(try world.overlapDynamic(crate))
        try world.remove(crate)
        XCTAssertNil(try world.overlapDynamic(proxy))
    }

    func testBoundsAndBodyOwnership() throws {
        let a = try PhysicsWorld(maxBodies: 1)
        let b = try PhysicsWorld(maxBodies: 1)
        let box = try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        XCTAssertThrowsError(try b.transform(of: box))
        XCTAssertThrowsError(try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic))
        XCTAssertThrowsError(try a.applyImpulse([.nan, 0, 0], to: box))
        XCTAssertThrowsError(try a.step(seconds: .infinity))
        try a.remove(box)
        XCTAssertThrowsError(try a.transform(of: box))
        _ = try a.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .stationary)
    }
}
