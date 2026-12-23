import AegisCore
import XCTest
import simd

final class NPCLocalAvoidanceTests: XCTestCase {
    func testOncomingAgentAvoidsSweptCollisionAndOrderingIsStable() throws {
        let walker = NPCLocalAvoidance.Neighbor(id: 1, position: [2, 0], velocity: [-1, 0], radius: 0.3)
        let distant = NPCLocalAvoidance.Neighbor(id: 2, position: [5, 5], velocity: .zero, radius: 0.3)
        func decide(_ others: [NPCLocalAvoidance.Neighbor]) throws -> NPCLocalAvoidance.Result {
            try NPCLocalAvoidance.choose(position: .zero, preferred: [1, 0], radius: 0.3,
                                         maxSpeed: 1, horizon: 2, neighbors: others)
        }
        let decision = try decide([walker, distant])
        XCTAssertEqual(decision, try decide([distant, walker]))
        guard case let .velocity(velocity) = decision else { return XCTFail("Expected a safe course") }
        XCTAssertNotEqual(velocity, [1, 0])
        let relative = walker.velocity - velocity
        let offset = walker.position
        let time = min(2, max(0, -simd_dot(offset, relative) / simd_length_squared(relative)))
        XCTAssertGreaterThanOrEqual(simd_length(offset + relative * time), 0.6 - 1e-10)
    }

    func testBlockedOverlapAndInvalidInput() throws {
        let incoming = NPCLocalAvoidance.Neighbor(id: 1, position: [0.9, 0], velocity: [-1, 0], radius: 0.5)
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: .zero, radius: 0.5,
            maxSpeed: 1, horizon: 1, neighbors: [incoming]), .overlapping)
        let close = NPCLocalAvoidance.Neighbor(id: 1, position: [1.01, 0], velocity: [-5, 0], radius: 0.5)
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: .zero, radius: 0.5,
            maxSpeed: 0, horizon: 1, neighbors: [close]), .blocked)
        XCTAssertThrowsError(try NPCLocalAvoidance.choose(position: .zero, preferred: [.nan, 0], radius: 0.5,
            maxSpeed: 1, horizon: 1, neighbors: []))
        XCTAssertThrowsError(try NPCLocalAvoidance.choose(position: .zero, preferred: .zero, radius: 0.5,
            maxSpeed: 1, horizon: 1, neighbors: [close, close]))
    }

    func testClearPreferredVelocityAndSpeedLimit() throws {
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: [2, 0], radius: 0.4,
            maxSpeed: 1, horizon: 1, neighbors: []), .velocity([1, 0]))
    }

    func testSlowClosingMotionStillChecksTheEntireHorizon() throws {
        let gap = 0x1p-20
        let closingSpeed = 0x1p-21
        let moving = NPCLocalAvoidance.Neighbor(id: 1, position: [1 + gap, 0],
                                                 velocity: [1 - closingSpeed, 0], radius: 0.5)
        let crossing = try NPCLocalAvoidance.choose(position: .zero, preferred: [1, 0], radius: 0.5,
                                                   maxSpeed: 1, horizon: 4, neighbors: [moving])
        XCTAssertEqual(crossing, .velocity([0.5, 0]))
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: [1, 0], radius: 0.5,
            maxSpeed: 1, horizon: 2, neighbors: [moving]), .velocity([1, 0]))

        let incoming = NPCLocalAvoidance.Neighbor(id: 1, position: [1 + gap, 0],
                                                   velocity: [-closingSpeed, 0], radius: 0.5)
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: .zero, radius: 0.5,
            maxSpeed: 0, horizon: 4, neighbors: [incoming]), .blocked)
        let departing = NPCLocalAvoidance.Neighbor(id: 1, position: [1 + gap, 0],
                                                    velocity: [closingSpeed, 0], radius: 0.5)
        XCTAssertEqual(try NPCLocalAvoidance.choose(position: .zero, preferred: .zero, radius: 0.5,
            maxSpeed: 0, horizon: 4, neighbors: [departing]), .velocity(.zero))
    }
}
