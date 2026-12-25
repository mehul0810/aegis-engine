import AegisCore
import XCTest

final class TrafficNeighborhoodTests: XCTestCase {
    func testCrossCellQueryUsesExistingAvoidanceAndStableOrdering() throws {
        let walker = NPCLocalAvoidance.Neighbor(id: 10, position: [63.5, 0], velocity: [1, 0], radius: 0.3)
        let vehicle = NPCLocalAvoidance.Neighbor(id: 11, position: [66, 0], velocity: [-2, 0], radius: 1)
        let distant = NPCLocalAvoidance.Neighbor(id: 12, position: [500, 500], velocity: .zero, radius: 1)
        let expected = try NPCLocalAvoidance.choose(position: walker.position, preferred: [1, 0],
            radius: walker.radius, maxSpeed: 1, horizon: 2, neighbors: [vehicle])
        for roster in [[walker, vehicle, distant], [distant, vehicle, walker]] {
            let index = try TrafficNeighborhood(actors: roster)
            XCTAssertEqual(try index.choose(actor: 10, preferred: [1, 0], maxSpeed: 1, horizon: 2),
                           .avoidance(expected))
        }
        XCTAssertNotEqual(expected, .velocity([1, 0]))
    }

    func testCrowdingFailsClosedRatherThanDroppingNeighbors() throws {
        let actor = NPCLocalAvoidance.Neighbor(id: 0, position: .zero, velocity: .zero, radius: 0.3)
        let crowd = (1...65).map { id in
            NPCLocalAvoidance.Neighbor(id: UInt64(id), position: [0.1, 0], velocity: .zero, radius: 0.3)
        }
        let index = try TrafficNeighborhood(actors: [actor] + crowd)
        XCTAssertEqual(try index.choose(actor: 0, preferred: [1, 0], maxSpeed: 1, horizon: 1), .congested)
        let limited = try TrafficNeighborhood(actors: [actor] + crowd, inspectionLimit: 2)
        XCTAssertEqual(try limited.choose(actor: 0, preferred: .zero, maxSpeed: 0, horizon: 1), .congested)
    }

    func testInvalidRosterAndQueryInputs() throws {
        let good = NPCLocalAvoidance.Neighbor(id: 1, position: .zero, velocity: .zero, radius: 0.3)
        let invalid = NPCLocalAvoidance.Neighbor(id: 2, position: [.nan, 0], velocity: .zero, radius: 0.3)
        XCTAssertThrowsError(try TrafficNeighborhood(actors: [good, invalid]))
        XCTAssertThrowsError(try TrafficNeighborhood(actors: [good, good]))
        XCTAssertThrowsError(try TrafficNeighborhood(actors: [good, invalid], capacity: 1))
        let index = try TrafficNeighborhood(actors: [good])
        XCTAssertThrowsError(try index.choose(actor: 2, preferred: .zero, maxSpeed: 1, horizon: 1))
        XCTAssertThrowsError(try index.choose(actor: 1, preferred: [.nan, 0], maxSpeed: 1, horizon: 1))
        XCTAssertEqual(try index.choose(actor: 1, preferred: [1, 0], maxSpeed: 1, horizon: 1),
                       .avoidance(.velocity([1, 0])))
    }
}
