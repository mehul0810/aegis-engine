import AegisCore
import XCTest

final class PopulationCadenceTests: XCTestCase {
    func testFullWindowExactlyOncePerInterval() throws {
        let bands: [PopulationCadence.Band] = [.init(count: 500, interval: 1),
            .init(count: 10_000, interval: 60), .init(count: 100_000, interval: 600)]
        XCTAssertThrowsError(try PopulationCadence(bands: bands, budget: 833))
        let schedule = try PopulationCadence(bands: bands, budget: 834)
        XCTAssertEqual(schedule.count, 110_500)
        var counts = Array(repeating: 0, count: schedule.count)
        for tick in UInt64(1)...600 {
            var last = -1, work = 0
            try schedule.visit(at: tick) { slot in
                XCTAssertGreaterThan(slot, last)
                last = slot
                work += 1
                counts[slot] += 1
            }
            XCTAssertLessThanOrEqual(work, schedule.maximumDue)
        }
        XCTAssertTrue(counts[..<500].allSatisfy { $0 == 600 })
        XCTAssertTrue(counts[500..<10500].allSatisfy { $0 == 10 })
        XCTAssertTrue(counts[10500...].allSatisfy { $0 == 1 })
    }

    func testInvalidPlansAndRetry() throws {
        for band in [PopulationCadence.Band(count: .max, interval: 1), .init(count: 1, interval: 0),
                     .init(count: 1, interval: .max), .init(count: -1, interval: 1)] {
            XCTAssertThrowsError(try PopulationCadence(bands: [band], budget: .max))
        }
        XCTAssertThrowsError(try PopulationCadence(bands: [.init(count: 131072, interval: 1),
                                                          .init(count: 1, interval: 1)], budget: .max))
        let plan = try PopulationCadence(bands: [.init(count: 5, interval: 2)], budget: 3)
        XCTAssertThrowsError(try plan.visit(at: 0) { _ in XCTFail() })
        XCTAssertThrowsError(try plan.visit(at: .max) { _ in throw PopulationCadence.Failure.invalidTick })
        var slots = [Int]()
        try plan.visit(at: .max) { slots.append($0) }
        XCTAssertEqual(slots, [0, 2, 4])
    }
}
