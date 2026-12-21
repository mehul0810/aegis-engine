import AegisCore
import XCTest

final class RampNavigationTests: XCTestCase {
    private func tile(x: Int = 1, z: Int = 1, spacing: SIMD2<Float> = [1, 1],
                      origin: SIMD3<Double> = .zero,
                      _ height: (Int, Int) -> Float) throws -> HeightfieldTile {
        var halo: [Float] = []
        for j in -1...z + 1 {
            for i in -1...x + 1 { halo.append(height(i, j)) }
        }
        return try XCTUnwrap(HeightfieldTile(origin: XCTUnwrap(WorldPosition(meters: origin)),
            cellsX: x, cellsZ: z, spacing: spacing, haloHeights: halo))
    }

    private func grid(_ tile: HeightfieldTile, grade: Float = 0.25, ceiling: Float = 4,
                      blockers: [NPCDecision.Cell] = [], walls: [Bounds] = []) -> NPCNavigationGrid? {
        NPCNavigationGrid(revision: 1, heightfield: tile, maximumGrade: grade, actorHeight: 1.75,
                          ceiling: ceiling, clearance: 0.25, obstacles: walls, blockers: blockers)
    }

    func testBothFacesAndFullHeightEnvelope() throws {
        let ridge = try tile { x, z in x == 1 && z == 1 ? 0.25 : 0 }
        let centre = try XCTUnwrap(ridge.surface(localX: 0.5, localZ: 0.5))
        XCTAssertEqual(centre.normal, [0, 1, 0])
        // Each uphill axis is 0.25 but the other triangle's grade is sqrt(2)/4.
        XCTAssertNil(try XCTUnwrap(grid(ridge)).footPosition(at: .zero))
        XCTAssertNotNil(try XCTUnwrap(grid(ridge, grade: 0.36)).footPosition(at: .zero))
        let reverse = try tile { x, z in x == 0 && z == 0 ? -0.25 : 0 }
        XCTAssertNil(try XCTUnwrap(grid(reverse)).footPosition(at: .zero))
        for rotated in [false, true] {
            let plane = try tile { x, z in Float(rotated ? z : x) / 4 }
            let limit = try XCTUnwrap(grid(plane, ceiling: 2))
            XCTAssertEqual(limit.footPosition(at: .zero), [0.5, 0.125, 0.5])
            XCTAssertNil(try XCTUnwrap(grid(plane, ceiling: Float(2).nextDown)).footPosition(at: .zero))
            XCTAssertNil(try XCTUnwrap(grid(plane, grade: Float(0.25).nextDown)).footPosition(at: .zero))
        }
    }

    func testRampDetourAndRefusal() throws {
        let ramp = try tile(x: 3, z: 2) { x, _ in Float(x) / 4 }
        let wall = Bounds([1, 0.5], [1, 0.5])
        for blocked in [false, true] {
            let map = try XCTUnwrap(grid(ramp, blockers: blocked ? [[1, 1]] : [], walls: [wall]))
            var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 8, sightRadius: 5, cosHalfFOV: 0))
            let result = try mind.advance(tick: 1, observer: .zero, facing: [1, 0],
                stimuli: [.init(id: 1, cell: [2, 0], visible: false, hearingRadius: 4, strength: 1)],
                grid: map, routeExpansionBudget: 6, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 })
            XCTAssertEqual(result.route, blocked ? .unreachable : .path([[0,0], [0,1], [1,1], [2,1], [2,0]]))
        }
    }

    func testUnsupportedTerrainAndInvalidLimitsRejected() throws {
        let fine = try tile(x: 2, z: 2) { _, _ in 0 }
        let coarse = try tile(spacing: [2, 2], origin: [2, 0, 0]) { _, _ in 0 }
        XCTAssertNil(grid(try XCTUnwrap(fine.transitioning(edge: .east, toCoarser: coarse))))
        XCTAssertNil(grid(try tile(spacing: [1, 2]) { _, _ in 0 }))
        XCTAssertNil(grid(fine, grade: .infinity))
        XCTAssertNil(grid(fine, grade: -1))
        XCTAssertNil(grid(fine, ceiling: .nan))
        XCTAssertNil(grid(try tile(spacing: [0.5, 0.5]) { _, _ in 0 }))
        XCTAssertNotNil(grid(fine, grade: 0))
    }

    func testCheckedPortalRequiresLevelLandingAndMatchingFrame() throws {
        typealias Nav = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Nav>
        let a = Nav.Sector(id: 1, generationID: 1), b = Nav.Sector(id: 2, generationID: 1)
        for mismatch in 0...4 {
            let step: Float = mismatch == 4 ? 409.6 : 1
            let width = Double(step + step / 2) + Double(step) / 2
            if mismatch == 4 { XCTAssertGreaterThan(width, Double(step * 2)) }
            let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: [width, 4, Double(step)]))
            let summaries = try [a, b].map { sector -> Nav.Summary in
                let first = sector == a
                let base: Double = mismatch == 4 ? 0 : 1e12
                let origin: SIMD3<Double> = [base + (first ? 0 : width), 0, 0]
                let surface = try tile(x: 2, spacing: [step, step], origin: origin) { x, _ in
                    if !first { return 0.25 }
                    if mismatch == 1 { return Float(x) / 8 + 0.0625 }
                    return x <= 0 ? 0 : 0.25
                }
                let map = try XCTUnwrap(grid(surface, grade: !first && mismatch == 2 ? 0.5 : 0.25))
                let seam = WorldSectorSeam(id: 9, neighborSectorID: first ? 2 : 1)
                let nav = try XCTUnwrap(Nav(grid: map, boundaryPortals: [
                    seam: (first ? [1, 0] : .zero, first ? .highX : .lowX)
                ]))
                let actual = try XCTUnwrap(surface.origin.offset(by: [0, 0, mismatch == 3 ? 1 : 0]))
                let manifest = try WorldSectorManifest(sectorID: sector.id, generationID: 1, origin: actual,
                    localBounds: bounds, residentBytes: 512, seams: [seam])
                let value = try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                    collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: nav))
                return try XCTUnwrap(Nav.Summary(value, endpoints: [first ? .zero : [1, 0]]))
            }
            let result = Nav.plan(in: summaries, from: a, cell: .zero, to: b, cell: [1, 0], maximumRegions: 2)
            if mismatch == 0 {
                guard case .corridor(let path) = result else { return XCTFail("missing heightfield landing") }
                XCTAssertEqual(path.seamIDs, [9])
            } else {
                XCTAssertEqual(result, .unreachable)
            }
        }
    }
}
