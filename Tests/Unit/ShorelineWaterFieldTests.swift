import AegisCore
import XCTest

final class ShorelineWaterFieldTests: XCTestCase {
    private func point(_ x: Double, _ y: Double = 0, _ z: Double = 0) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, y, z]))
    }

    private func clock() throws -> EnvironmentTransition {
        let calm = try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: 0,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
        return try XCTUnwrap(EnvironmentTransition(startMillisecondOfDay: 0,
            durationMilliseconds: 1, from: calm, to: calm))
    }

    private func field(origin: WorldPosition, leftDepth: Double, rightDepth: Double,
                       leftFlow: Double, rightFlow: Double) throws -> ShorelineWaterField {
        let left = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: leftDepth, currentXZ: [leftFlow, 0]))
        let right = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: rightDepth, currentXZ: [rightFlow, 0]))
        return try XCTUnwrap(ShorelineWaterField(origin: origin, width: 2, height: 2, spacingMeters: 2,
            nodes: [left, right, left, right], foamBandMeters: 1))
    }

    func testDryShoreWetBuoyancyAndOutOfFieldAreSeparate() throws {
        let west = try field(origin: point(-2), leftDepth: -1, rightDepth: 1, leftFlow: 0, rightFlow: 1)
        let water = try XCTUnwrap(WaterSurface(center: point(0), halfExtent: [10, 10],
            depth: 5, tideAmplitude: 0, flow: .zero, waves: []))
        let environment = try clock()
        let dry = try XCTUnwrap(west.sample(surface: water, at: point(-1.5), clock: environment, elapsedMilliseconds: 0))
        XCTAssertEqual(dry.signedDepth, -0.5)
        XCTAssertNil(dry.wetSurface)
        XCTAssertEqual(dry.shoreFoamWeight, 0)
        let edge = try XCTUnwrap(west.sample(surface: water, at: point(-1), clock: environment, elapsedMilliseconds: 0))
        XCTAssertEqual(edge.signedDepth, 0)
        XCTAssertNil(edge.wetSurface)
        let shallow = try XCTUnwrap(west.sample(surface: water, at: point(-0.5),
            clock: environment, elapsedMilliseconds: 0))
        XCTAssertEqual(shallow.signedDepth, 0.5)
        XCTAssertEqual(shallow.shoreFoamWeight, 1)
        let wet = try XCTUnwrap(shallow.wetSurface)
        XCTAssertEqual(wet.position.meters, [-0.5, 0, 0])
        XCTAssertEqual(wet.velocity, [0.75, 0, 0])
        let force = try XCTUnwrap(wet.forceNewtons(boxSize: [1, 1, 1], bodyVelocity: .zero))
        XCTAssertEqual(force.x, 750, accuracy: 1e-9)
        XCTAssertEqual(force.y, 4905, accuracy: 1e-9)
        XCTAssertNil(wet.forceNewtons(boxSize: [1, 2, 1], bodyVelocity: .zero)) // intersects bed
        XCTAssertNil(west.sample(surface: water, at: try point(0.1), clock: environment, elapsedMilliseconds: 0))
    }

    func testAdjacentTilesUseSamePhaseCurrentAndFoamAtBoundary() throws {
        let center = try point(1e12, 20, -1e12)
        let westOrigin = try XCTUnwrap(center.offset(by: [-2, 0, 0]))
        let west = try field(origin: westOrigin, leftDepth: 0.1, rightDepth: 0.5, leftFlow: 0, rightFlow: 1)
        let east = try field(origin: center, leftDepth: 0.5, rightDepth: 3, leftFlow: 1, rightFlow: 3)
        let wave = try XCTUnwrap(WaterSurface.Wave(direction: [1, 1], wavelength: 10,
            amplitude: 0.05, periodMilliseconds: 2_000))
        let water = try XCTUnwrap(WaterSurface(center: center, halfExtent: [10, 10], depth: 5,
            tideAmplitude: 0.1, flow: .zero, waves: [wave]))
        let environment = try clock()
        let seam = try XCTUnwrap(center.offset(by: [0, 0, 1]))
        for time: UInt64 in [0, 250, 1_000, 43_200_000, .max] {
            let a = try XCTUnwrap(west.sample(surface: water, at: seam, clock: environment, elapsedMilliseconds: time))
            let b = try XCTUnwrap(east.sample(surface: water, at: seam, clock: environment, elapsedMilliseconds: time))
            XCTAssertEqual(a, b)
            XCTAssertNotNil(a.wetSurface)
            let wet = try XCTUnwrap(a.wetSurface)
            XCTAssertEqual(wet.velocity.x, 1)
            XCTAssertEqual(wet.velocity.z, 0)
            let constant = try XCTUnwrap(water.sample(at: seam, clock: environment, elapsedMilliseconds: time))
            XCTAssertEqual(wet.position, constant.position)
            XCTAssertEqual(wet.normal, constant.normal)
            let slopeX = -wet.normal.x / wet.normal.y
            XCTAssertEqual(wet.velocity.y - constant.velocity.y, slopeX, accuracy: 1e-12)
        }

        typealias Window = WorldSectorWindow<Int, ShorelineWaterField>
        var stream = try XCTUnwrap(Window(maximumSectors: 1, maximumSectorBytes: 4096, maximumResidentBytes: 4096))
        let request = Window.Request(id: 0, origin: center, residentBytes: 4096, generationID: 2)
        let expected = east.sample(surface: water, at: seam, clock: environment, elapsedMilliseconds: 250)
        for _ in 0..<2 {
            try stream.reconcile([request]) { _ in east }
            XCTAssertEqual(stream.payload(for: request)?.sample(surface: water, at: seam,
                clock: environment, elapsedMilliseconds: 250), expected)
            try stream.reconcile([]) { _ in east }
            XCTAssertEqual(stream.residentBytes, 0)
        }
    }

    func testRejectsDiscontinuousOrMisalignedNeighborBeforeAdmission() throws {
        let center = try point(1e12, 20, -1e12)
        let west = try field(origin: point(1e12 - 2, 0, -1e12),
            leftDepth: 0.1, rightDepth: 0.5, leftFlow: 0, rightFlow: 1)
        let east = try field(origin: center, leftDepth: 0.5, rightDepth: 3, leftFlow: 1, rightFlow: 3)
        XCTAssertTrue(west.sharesContinuousEdge(.east, with: east))
        XCTAssertTrue(east.sharesContinuousEdge(.west, with: west))
        XCTAssertFalse(east.sharesContinuousEdge(.east, with: west))
        XCTAssertFalse(east.sharesContinuousEdge(.west, with: east))
        let badDepth = try field(origin: center, leftDepth: 0.6, rightDepth: 3, leftFlow: 1, rightFlow: 3)
        let badFlow = try field(origin: center, leftDepth: 0.5, rightDepth: 3, leftFlow: 2, rightFlow: 3)
        let shifted = try field(origin: point(1e12, 20, -1e12 + 1),
            leftDepth: 0.5, rightDepth: 3, leftFlow: 1, rightFlow: 3)
        XCTAssertFalse(west.sharesContinuousEdge(.east, with: badDepth))
        XCTAssertFalse(west.sharesContinuousEdge(.east, with: badFlow))
        XCTAssertFalse(west.sharesContinuousEdge(.east, with: shifted))

        let flat = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 1, currentXZ: .zero))
        func tile(_ origin: WorldPosition, _ foam: Double, _ spacing: Double = 2) throws -> ShorelineWaterField {
            try XCTUnwrap(ShorelineWaterField(origin: origin, width: 2, height: 2,
                spacingMeters: spacing, nodes: Array(repeating: flat, count: 4), foamBandMeters: foam))
        }
        let north = try tile(point(0, 0, -2), 1)
        let south = try tile(point(0), 1)
        XCTAssertTrue(north.sharesContinuousEdge(.south, with: south))
        XCTAssertTrue(south.sharesContinuousEdge(.north, with: north))
        XCTAssertFalse(north.sharesContinuousEdge(.south, with: try tile(point(0), 2)))
        XCTAssertFalse(north.sharesContinuousEdge(.south, with: try tile(point(0), 1, 1)))
    }

    func testInvalidFieldShapesAndCurrentRejectedAndBilinearCornersBounded() throws {
        XCTAssertNil(ShorelineWaterField.Node(meanDepth: .nan, currentXZ: .zero))
        XCTAssertNil(ShorelineWaterField.Node(meanDepth: 1, currentXZ: [50, 50]))
        XCTAssertNil(ShorelineWaterField.Node(meanDepth: 1, currentXZ: [.infinity, 0]))
        let zero = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 0, currentXZ: .zero))
        let near = try point(0)
        XCTAssertNil(ShorelineWaterField(origin: near, width: Int.max, height: Int.max, spacingMeters: 1,
            nodes: [], foamBandMeters: 1))
        XCTAssertNil(ShorelineWaterField(origin: near, width: 2, height: 2, spacingMeters: 1,
            nodes: [zero], foamBandMeters: 1))
        XCTAssertNil(ShorelineWaterField(origin: try point(1e24), width: 2, height: 2, spacingMeters: 1,
            nodes: Array(repeating: zero, count: 4), foamBandMeters: 1))
        let a = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 1, currentXZ: [10, 0]))
        let b = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 2, currentXZ: [20, 0]))
        let c = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 3, currentXZ: [0, 10]))
        let d = try XCTUnwrap(ShorelineWaterField.Node(meanDepth: 4, currentXZ: [0, 20]))
        let field = try XCTUnwrap(ShorelineWaterField(origin: near, width: 2, height: 2,
            spacingMeters: 2, nodes: [a, b, c, d], foamBandMeters: 1))
        let middle = try XCTUnwrap(field.bed(at: point(1, 0, 1)))
        XCTAssertEqual(middle.meanDepth, 2.5)
        XCTAssertEqual(middle.currentXZ, [7.5, 7.5])
        XCTAssertEqual(field.bed(at: try point(2, 0, 2))?.meanDepth, 4)
    }
}
