import AegisCore
import XCTest

final class FoliagePatchTests: XCTestCase {
    private func patch(_ x: Int64, width: Int, density: Int = 1000, limit: Int = 8) throws -> FoliagePatch {
        try FoliagePatch(seed: 7, firstCell: [x, -1], width: width, height: 1,
            mask: Array(repeating: .init(species: 2, densityPermille: density), count: width),
            species: [1, 2], maximumInstances: limit)
    }

    func testPlacementAndNestedThinningAreIndependentOfPartition() throws {
        let strip = try patch(-4, width: 8)
        let east = try patch(0, width: 4)
        let west = try patch(-4, width: 4)
        for detail in [0, 250, 500, 1000] {
            let joined = try west.instances(retainingPermille: detail) + east.instances(retainingPermille: detail)
            XCTAssertEqual(try strip.instances(retainingPermille: detail), joined)
        }
        let full = try strip.instances(retainingPermille: 1000)
        XCTAssertEqual(full.count, 8)
        XCTAssertEqual(full.first?.offset, SIMD2<Float>(40999, 48445) * (0.75 / 65536) + SIMD2(repeating: 0.125))
        XCTAssertEqual(try strip.instances(retainingPermille: 250), [full[2], full[3]])
        XCTAssertEqual(try strip.instances(retainingPermille: 500), Array(full[2...5]) + [full[7]])
        XCTAssertEqual(try patch(-4, width: 8, density: 500).instances(retainingPermille: 1000),
                       [full[1], full[2], full[5], full[7]])
        XCTAssertTrue(try strip.instances(retainingPermille: 0).isEmpty)
        XCTAssertThrowsError(try strip.instances(retainingPermille: 1001))
    }

    func testWindRemainsContinuousAcrossZeroAndRepeatsAfterEviction() throws {
        typealias Window = WorldSectorWindow<Int, FoliagePatch>
        var window = try XCTUnwrap(Window(maximumSectors: 1, maximumSectorBytes: 1024,
                                         maximumResidentBytes: 1024))
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 0, -1e12]))
        let request = Window.Request(id: 9, origin: origin, residentBytes: 1024)
        let calm = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
        let wind = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 1000,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
        var previous: [SIMD2<Float>]?
        for _ in 0..<2 {
            try window.reconcile([request]) { _ in try self.patch(-1, width: 2) }
            let tile = try XCTUnwrap(window.payload(for: 9))
            let plants = try tile.instances(retainingPermille: 1000)
            XCTAssertEqual(plants.count, 2)
            let offsets = try plants.map { plant in
                XCTAssertEqual(plant.bend(weather: calm, elapsedMilliseconds: .max, maximumMeters: 1), .zero)
                XCTAssertNil(plant.bend(weather: wind, elapsedMilliseconds: 0, maximumMeters: .nan))
                let value = try XCTUnwrap(plant.bend(weather: wind, elapsedMilliseconds: 1000, maximumMeters: 1))
                XCTAssertEqual(plant.bend(weather: wind, elapsedMilliseconds: 9000, maximumMeters: 1), value)
                XCTAssertTrue((0.5...1).contains(value.x))
                XCTAssertEqual(value.y, 0)
                return value
            }
            XCTAssertLessThan(abs(offsets[0].x - offsets[1].x), 0.062)
            if let previous { XCTAssertEqual(previous, offsets) }
            previous = offsets
            try window.reconcile([]) { _ in throw FoliagePatch.Failure.invalidRecipe }
            XCTAssertEqual(window.residentBytes, 0)
            XCTAssertNil(window.payload(for: 9))
        }
    }

    func testInvalidMaskOverflowAndBudgetRecovery() throws {
        for dimensions in [(0, 1), (1, 2), (Int.max, Int.max), (65, 64)] {
            XCTAssertThrowsError(try FoliagePatch(seed: 1, firstCell: .zero, width: dimensions.0,
                height: dimensions.1, mask: [], species: [2], maximumInstances: 1))
        }
        for species: [UInt64] in [[1], [2, 2], []] {
            XCTAssertThrowsError(try FoliagePatch(seed: 1, firstCell: .zero, width: 1, height: 1,
                mask: [.init(species: 2, densityPermille: 0)], species: species, maximumInstances: 1))
        }
        XCTAssertThrowsError(try patch(.max, width: 2))
        XCTAssertThrowsError(try patch(0, width: 1, density: -1))
        XCTAssertThrowsError(try patch(0, width: 1, density: 1001))
        XCTAssertThrowsError(try patch(.min, width: 8, limit: 7)) {
            XCTAssertEqual($0 as? FoliagePatch.Failure, .capacity)
        }
        XCTAssertEqual(try patch(.min, width: 8).instances(retainingPermille: 1000).count, 8)
        XCTAssertEqual(try patch(.max, width: 1, density: 0, limit: 0).instances(retainingPermille: 1000), [])
    }
}
