import AegisCore
import XCTest

final class StreetInteriorTests: XCTestCase {
    func testWalkingThroughDoorBothWaysButNotThroughAdjacentWall() throws {
        let building = Bounds([9.5, 0], [22, 11])
        let room = try XCTUnwrap(StreetInterior(bounds: building, doorCenter: 7, doorWidth: 2.4))
        func layout(z: Float) -> StreetLayout {
            StreetLayout(footprint: Bounds([-23, -40], [24, 15]), buildings: [building],
                         playerStart: [-1, z], carStart: [-1, 2], goal: [-1, -29], interiors: [0: room])
        }
        func move(_ scene: inout StreetSimulation, _ frames: Int, _ controls: Controls) {
            for _ in 0..<frames { scene.advance(elapsed: StreetSimulation.fixedStep, controls: controls) }
        }
        var through = StreetSimulation(layout: layout(z: 7))
        move(&through, 45, Controls(steer: 1))
        move(&through, 235, Controls(throttle: 1))
        XCTAssertTrue(room.bounds.contains(through.snapshot.player.position, margin: -0.4))
        move(&through, 110, Controls(throttle: -1))
        XCTAssertLessThan(through.snapshot.player.position.x, room.bounds.lower.x - 0.4)
        move(&through, 110, Controls(throttle: 1))
        XCTAssertTrue(room.bounds.contains(through.snapshot.player.position, margin: -0.4))

        var blocked = StreetSimulation(layout: layout(z: 10))
        move(&blocked, 45, Controls(steer: 1))
        move(&blocked, 235, Controls(throttle: 1))
        XCTAssertEqual(blocked.snapshot.player.position.x, room.bounds.lower.x - 0.35, accuracy: 0.06)
    }

    func testWestDoorStillAllowsEntryAndExit() throws {
        let building = Bounds([-15, 0], [-9, 8])
        let room = try XCTUnwrap(StreetInterior(bounds: building, doorCenter: 4, doorWidth: 2))
        let layout = StreetLayout(footprint: Bounds([-25, -44], [25, 16]), buildings: [building],
                                  playerStart: [1, 4], carStart: [1, -20], goal: [0, -32], interiors: [0: room])
        var simulation = StreetSimulation(layout: layout)
        for _ in 0..<45 { simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(steer: -1)) }
        for _ in 0..<235 { simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1)) }
        XCTAssertTrue(room.bounds.contains(simulation.snapshot.player.position, margin: -0.4))
        for _ in 0..<110 { simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: -1)) }
        XCTAssertGreaterThan(simulation.snapshot.player.position.x, room.bounds.upper.x + 0.4)
    }

    func testDoorFacesStreetFromBothSides() throws {
        let east = try XCTUnwrap(StreetInterior(bounds: Bounds([9, 0], [15, 8]), doorCenter: 4, doorWidth: 2))
        let west = try XCTUnwrap(StreetInterior(bounds: Bounds([-15, 0], [-9, 8]), doorCenter: 4, doorWidth: 2))
        XCTAssertEqual(east.doorway.lower.x, 9)
        XCTAssertEqual(west.doorway.upper.x, -9)
        for room in [east, west] {
            XCTAssertEqual(room.streetFacingWalls.count, 2)
            XCTAssertEqual(Array(room.walls.prefix(2)), room.streetFacingWalls)
            XCTAssertEqual(room.walls.count, 5)
            XCTAssertEqual(room.streetFacingWalls[0].upper.y, room.doorway.lower.y)
            XCTAssertEqual(room.streetFacingWalls[1].lower.y, room.doorway.upper.y)
        }
        XCTAssertNil(StreetInterior(bounds: east.bounds, doorCenter: 0, doorWidth: 1.2))
        XCTAssertNil(StreetInterior(bounds: east.bounds, doorCenter: 4, doorWidth: .nan))
    }
}
