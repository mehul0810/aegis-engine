@testable import AegisPhysics
import XCTest

final class PhysicsImpulseBatchTests: XCTestCase {
    func testBatchRejectsCumulativeSpeedWithoutApplyingEarlierImpulses() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let point = SIMD3<Float>.zero
        let before = try world.velocity(at: point, of: body)
        XCTAssertThrowsError(try world.applyPointImpulses([
            (point, [300, 0, 0]), (point, [300, 0, 0])
        ], to: body))
        XCTAssertEqual(try world.velocity(at: point, of: body), before)
        try world.applyPointImpulses([(point, [100, 0, 0]), (point, [100, 0, 0])], to: body)
        XCTAssertEqual(try world.velocity(at: point, of: body).x, 200, accuracy: 0.01)
    }

    func testBatchRejectsCumulativeSpinWithoutApplyingEarlierImpulses() throws {
        let world = try PhysicsWorld(maxBodies: 1, gravity: .zero)
        let body = try world.createBox(position: .zero, halfExtent: [0.5, 0.5, 0.5], motion: .dynamic)
        let before = try world.velocity(at: [0.5, 0, 0], of: body)
        XCTAssertThrowsError(try world.applyPointImpulses([
            ([0.5, 0, 0], [0, 100, 0]), ([0.5, 0, 0], [0, 100, 0])
        ], to: body))
        XCTAssertEqual(try world.velocity(at: [0.5, 0, 0], of: body), before)
    }
}
