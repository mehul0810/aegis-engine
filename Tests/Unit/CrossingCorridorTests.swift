import AegisCore
import XCTest

final class CrossingCorridorTests: XCTestCase {
    func testDrainBeforeAdmissionAndRefuseInconsistentOccupancy() throws {
        let road = try CrossingCorridor(zones: [.init(lower: 0, upper: 5), .init(lower: 10, upper: 15)], clearance: 2)
        func plan(_ cars: [Double], occupied: Bool = false) throws -> CrossingCorridor.Plan {
            try road.plan(frontToBack: cars, demand: [true, true], occupied: [occupied, false],
                          spacing: 4, maximumTravel: 20)
        }
        let held = try plan([3, -4, -9])
        XCTAssertEqual(held.pedestriansMayEnter, [false, true])
        XCTAssertEqual(held.travelLimits, [5, 2, 1])
        XCTAssertThrowsError(try plan([3], occupied: true))
        XCTAssertThrowsError(try plan([1, 0]))
        XCTAssertThrowsError(try plan([.nan]))
        let open = try plan([7, -2], occupied: true)
        XCTAssertEqual(open.pedestriansMayEnter, [true, true])
        XCTAssertEqual(open.travelLimits, [1, 0])
    }
}
