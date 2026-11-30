import XCTest
@testable import AegisCore

final class WorldPositionTests: XCTestCase {
    func testRelativeConversionPreservesLocalMetersAtLargeAbsoluteCoordinates() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [1_000_000_000_000, -1_000_000_000_000, 2_000_000_000_000]))
        let point = try XCTUnwrap(WorldPosition(meters: [1_000_000_000_000.25, -999_999_999_997.5, 1_999_999_999_996]))

        let local = try XCTUnwrap(point.relative(to: origin, maximumAxisOffsetMeters: 10))

        XCTAssertEqual(local.x, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(local.y, 2.5, accuracy: 0.000_001)
        XCTAssertEqual(local.z, -4, accuracy: 0.000_001)
    }

    func testOffsetKeepsAbsoluteCoordinatesInDoublePrecision() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [8_000_000_000_000_000, 0, 0]))
        let moved = try XCTUnwrap(origin.offset(by: [1, -2, 3]))

        XCTAssertEqual(moved.meters.x - origin.meters.x, 1)
        XCTAssertEqual(moved.meters.y, -2)
        XCTAssertEqual(moved.meters.z, 3)
    }

    func testRejectsNonfiniteWorldPositionsAndOffsets() throws {
        XCTAssertNil(WorldPosition(meters: [.nan, 0, 0]))
        XCTAssertNil(WorldPosition(meters: [0, .infinity, 0]))
        let origin = try XCTUnwrap(WorldPosition(meters: [Double.greatestFiniteMagnitude, 0, 0]))
        XCTAssertNil(origin.offset(by: [Double.greatestFiniteMagnitude, 0, 0]))
        XCTAssertNil(origin.offset(by: [.infinity, 0, 0]))
    }

    func testRelativeConversionRequiresExplicitValidLocalBudget() throws {
        let origin = try XCTUnwrap(WorldPosition(meters: [0, 0, 0]))
        let point = try XCTUnwrap(WorldPosition(meters: [12, -3, 0.5]))

        XCTAssertNil(point.relative(to: origin, maximumAxisOffsetMeters: 10))
        XCTAssertNil(point.relative(to: origin, maximumAxisOffsetMeters: 0))
        XCTAssertNil(point.relative(to: origin, maximumAxisOffsetMeters: .infinity))
        XCTAssertEqual(point.relative(to: origin, maximumAxisOffsetMeters: 12)?.x, 12)
    }

    func testRelativeConversionRejectsUnrepresentableDelta() throws {
        let near = try XCTUnwrap(WorldPosition(meters: [Double.greatestFiniteMagnitude, 0, 0]))
        let far = try XCTUnwrap(WorldPosition(meters: [-Double.greatestFiniteMagnitude, 0, 0]))

        XCTAssertNil(far.relative(to: near, maximumAxisOffsetMeters: Double(Float.greatestFiniteMagnitude)))
    }
}
