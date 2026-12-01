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

    func testExplicitFacingBuildsAllFourWallsAndDoorways() throws {
        let bounds = Bounds([-4, -5], [6, 5])
        let examples: [(StreetInterior.Facing, Bounds)] = [
            (.lowX, Bounds([-4, -1], [-3.76, 1])),
            (.highX, Bounds([5.76, -1], [6, 1])),
            (.lowZ, Bounds([-1, -5], [1, -4.76])),
            (.highZ, Bounds([-1, 4.76], [1, 5])),
        ]
        for (facing, door) in examples {
            let room = try XCTUnwrap(StreetInterior(bounds: bounds, facing: facing, doorCenter: 0, doorWidth: 2))
            XCTAssertEqual(room.bounds, bounds)
            XCTAssertEqual(room.facing, facing)
            XCTAssertEqual(room.facingNegativeX, facing == .lowX)
            XCTAssertEqual(room.doorway, door)
            XCTAssertEqual(room.walls.count, 5)
            XCTAssertEqual(Array(room.walls.prefix(2)), room.streetFacingWalls)
            let tangent = facing == .lowX || facing == .highX ? 1 : 0
            XCTAssertEqual(room.streetFacingWalls[0].upper[tangent], door.lower[tangent])
            XCTAssertEqual(room.streetFacingWalls[1].lower[tangent], door.upper[tangent])
            // At the opening centre, collision walls leave a person-sized gap;
            // both sides of the frontage remain closed.
            let opening = (door.lower + door.upper) / 2
            XCTAssertFalse(room.walls.contains { $0.contains(opening, margin: 0.35) })
            for wall in room.streetFacingWalls {
                let point = (wall.lower + wall.upper) / 2
                XCTAssertTrue(wall.contains(point))
            }
        }
        // A general room need not be placed beside the street-lab origin.
        XCTAssertNil(StreetInterior(bounds: bounds, doorCenter: 0, doorWidth: 2))
    }

    func testExplicitFacingRejectsInvalidAndUnrepresentableGeometry() {
        let bounds = Bounds([-4, -5], [6, 5])
        for facing in StreetInterior.Facing.allCases {
            for invalid: Float in [.nan, .infinity, -.infinity] {
                XCTAssertNil(StreetInterior(bounds: bounds, facing: facing, doorCenter: invalid, doorWidth: 2))
                XCTAssertNil(StreetInterior(bounds: bounds, facing: facing, doorCenter: 0, doorWidth: invalid))
            }
            XCTAssertNil(StreetInterior(bounds: bounds, facing: facing, doorCenter: 0, doorWidth: 1.19))
            XCTAssertNil(StreetInterior(bounds: bounds, facing: facing, doorCenter: 0, doorWidth: 3.01))
            XCTAssertNil(StreetInterior(bounds: bounds, facing: facing, doorCenter: 5, doorWidth: 2))
            XCTAssertNil(StreetInterior(bounds: Bounds([0, 0], [2, 2]), facing: facing,
                                        doorCenter: 1, doorWidth: 1.2))
        }
        let huge = Bounds([-Float.greatestFiniteMagnitude, 0], [Float.greatestFiniteMagnitude, 10])
        XCTAssertNil(StreetInterior(bounds: huge, facing: .lowX, doorCenter: 5, doorWidth: 2))
        let coarse = Bounds([16_777_216, 0], [16_777_232, 8])
        XCTAssertNil(StreetInterior(bounds: coarse, facing: .lowX, doorCenter: 4, doorWidth: 2))
        XCTAssertNil(StreetInterior(bounds: coarse, facing: .lowZ, doorCenter: 16_777_224, doorWidth: 2))
    }

    func testLegacyInitializerKeepsItsFacingAndGeometry() throws {
        for bounds in [Bounds([9, 0], [15, 8]), Bounds([-15, 0], [-9, 8])] {
            let legacy = try XCTUnwrap(StreetInterior(bounds: bounds, doorCenter: 4, doorWidth: 2))
            let facing: StreetInterior.Facing = bounds.lower.x > 0 ? .lowX : .highX
            let explicit = try XCTUnwrap(StreetInterior(bounds: bounds, facing: facing, doorCenter: 4, doorWidth: 2))
            XCTAssertEqual(legacy, explicit)
        }
    }

    func testZFacingDoorsSupportWalkingBothWaysAndBlockWalls() throws {
        let bounds = Bounds([-4, -5], [6, 5])
        for facing: StreetInterior.Facing in [.lowZ, .highZ] {
            let room = try XCTUnwrap(StreetInterior(bounds: bounds, facing: facing, doorCenter: 0, doorWidth: 2))
            let outside: Float = facing == .lowZ ? -7 : 7
            let throttle: Float = facing == .lowZ ? -1 : 1
            func simulation(_ x: Float) -> StreetSimulation {
                StreetSimulation(layout: StreetLayout(footprint: Bounds([-20, -20], [20, 20]),
                    buildings: [bounds], playerStart: [x, outside], carStart: [15, 15], goal: [0, -18],
                    interiors: [0: room]))
            }
            func move(_ simulation: inout StreetSimulation, _ throttle: Float, _ steps: Int) {
                for _ in 0..<steps {
                    simulation.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: throttle))
                }
            }
            var through = simulation(0)
            move(&through, throttle, 75)
            XCTAssertTrue(bounds.contains(through.snapshot.player.position, margin: -0.35))
            move(&through, -throttle, 75)
            XCTAssertGreaterThan(abs(through.snapshot.player.position.y), 5.35)
            var blocked = simulation(3)
            move(&blocked, throttle, 75)
            XCTAssertGreaterThanOrEqual(abs(blocked.snapshot.player.position.y), 5.34)
        }
    }

}
