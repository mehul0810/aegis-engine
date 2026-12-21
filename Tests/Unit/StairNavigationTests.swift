import AegisCore
import XCTest

final class StairNavigationTests: XCTestCase {
    typealias Grid = NPCNavigationGrid
    typealias Tread = Grid.Tread

    private func line(_ treads: [Tread?], step: Float = 0.25, height: Float = 1.75,
                      clearance: Float = 0.25, vertical: Bool = false,
                      blockers: [Grid.Cell] = [], walls: [Bounds] = []) -> Grid? {
        Grid(revision: 1, width: vertical ? 1 : treads.count, height: vertical ? treads.count : 1,
             origin: [0.5, 0.5], spacing: 1, clearance: clearance, obstacles: walls, blockers: blockers,
             treads: treads, actorHeight: height, maximumStep: step)
    }

    func testTreadAndOverheadLimitsInBothDirections() throws {
        let upper = Tread(floor: 0.25, ceiling: 3)
        let lower = Tread(floor: 0, ceiling: 2)
        for vertical in [false, true] {
            let end = Grid.Cell(vertical ? 0 : 1, vertical ? 1 : 0)
            func verify(_ grid: Grid?, allowed: Bool) throws {
                let map = try XCTUnwrap(grid)
                for (start, goal) in [(Grid.Cell.zero, end), (end, Grid.Cell.zero)] {
                    var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 10, sightRadius: 5, cosHalfFOV: 0))
                    let result = try mind.advance(tick: 1, observer: start, facing: [1, 0],
                        stimuli: [.init(id: 1, cell: goal, visible: false, hearingRadius: 3, strength: 1)],
                        grid: map, routeExpansionBudget: 2, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 })
                    XCTAssertEqual(result.route, allowed ? .path([start, goal]) : .unreachable)
                }
            }
            try verify(line([lower, upper], vertical: vertical), allowed: true)
            try verify(line([lower, upper], step: Float(0.25).nextDown, vertical: vertical), allowed: false)
            // Both centres fit individually. Only the transition lacks headroom.
            try verify(line([lower, upper], height: Float(1.75).nextUp, vertical: vertical), allowed: false)
            let centre: SIMD2<Float> = vertical ? [0.5, 1] : [1, 0.5]
            try verify(line([lower, upper], vertical: vertical, walls: [Bounds(centre, centre)]), allowed: false)
        }
    }

    func testFootTargetsAndMalformedSupport() throws {
        let low = Tread(floor: 0, ceiling: 1.5)
        let open = Tread(floor: 1, ceiling: 3)
        let map = try XCTUnwrap(line([low, nil, open, open], blockers: [[3, 0]]))
        XCTAssertEqual(map.footPosition(at: [2, 0]), [2.5, 1, 0.5])
        for cell: Grid.Cell in [[0, 0], [1, 0], [3, 0], [.max, .min]] {
            XCTAssertNil(map.footPosition(at: cell))
        }
        XCTAssertNil(line([.init(floor: .nan, ceiling: 2)]))
        XCTAssertNil(line([.init(floor: 1, ceiling: 1)]))
        XCTAssertNil(line([.init(floor: 1, ceiling: .infinity)]))
        XCTAssertNil(line([open], step: -1))
        XCTAssertNil(line([open], step: .infinity))
        XCTAssertNil(line([open], height: 0))
        XCTAssertNil(line([open], clearance: 0.5))
        XCTAssertNotNil(Grid(revision: 1, width: 4, height: 1, origin: .zero, spacing: 0.1, clearance: 0.04,
                             obstacles: [], blockers: [], treads: Array(repeating: open, count: 4),
                             actorHeight: 1, maximumStep: 0))
        XCTAssertNil(Grid(revision: 1, width: 2, height: 1, origin: [16_777_216, 0], spacing: 2.5, clearance: 1.125,
                          obstacles: [], blockers: [], treads: [open, open], actorHeight: 1, maximumStep: 0))
        XCTAssertNil(Grid(revision: 1, width: 2, height: 1, origin: .zero, spacing: 1, clearance: 0,
                          obstacles: [], blockers: [], treads: [open], actorHeight: 1, maximumStep: 0))
    }

    func testStairsMeetLandingAcrossSectorOrigins() throws {
        typealias Navigation = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Navigation>
        typealias Window = WorldSectorWindow<UInt64, Generation>
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, 1e12, -1e12]))
        let upper = try XCTUnwrap(origin.offset(by: [3, 0.5, 0]))
        let first = Navigation.Sector(id: 1, generationID: 1)
        let second = Navigation.Sector(id: 2, generationID: 1)
        for mismatch in 0...4 {
            var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 512, maximumResidentBytes: 1024))
            let requests = [Window.Request(id: 1, origin: origin, residentBytes: 512, generationID: 1),
                            Window.Request(id: 2, origin: upper, residentBytes: 512, generationID: 1)]
            try window.reconcile(requests, validate: Generation.matches) { request in
                let stairs = request.id == 1
                let seam = WorldSectorSeam(id: 1, neighborSectorID: 3 - request.id)
                let levels: [Float] = stairs ? [0, 0.25, 0.5] : [mismatch == 1 ? 0.00001 : 0]
                let map = try XCTUnwrap(self.line(levels.map { Tread(floor: $0, ceiling: 3) },
                                                  step: !stairs && mismatch == 4 ? 0.125 : 0.25,
                                                  height: !stairs && mismatch == 2 ? 1.5 : 1.75))
                let grid = try XCTUnwrap(Navigation(grid: map, boundaryPortals: [
                    seam: (stairs ? [2, 0] : .zero, stairs ? .highX : .lowX)
                ]))
                let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero,
                    maximum: [Double(levels.count), !stairs && mismatch == 3 ? 1.5 : 3, 1]))
                let manifest = try WorldSectorManifest(sectorID: request.id, generationID: 1, origin: request.origin,
                    localBounds: bounds, residentBytes: 512, seams: [seam])
                return try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                    collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: grid))
            }
            let summaries = try requests.map { request in
                try XCTUnwrap(Navigation.Summary(XCTUnwrap(window.payload(for: request.id)), endpoints: [.zero]))
            }
            for (source, goal) in [(first, second), (second, first)] {
                let plan = Navigation.plan(in: summaries, from: source, cell: .zero, to: goal, cell: .zero, maximumRegions: 2)
                let live = Navigation.discover(in: window, from: source, cell: .zero, to: goal, cell: .zero,
                                               maximumRegions: 2, maximumExpansions: 3)
                if mismatch != 0 {
                    XCTAssertEqual(plan, .unreachable)
                    XCTAssertEqual(live, .unreachable)
                } else {
                    guard case .corridor = plan, case .path(let segments, 3) = live else {
                        return XCTFail("aligned landing disconnected")
                    }
                    XCTAssertEqual(segments.map { $0.cells.count }, source == first ? [3, 1] : [1, 3])
                }
            }
        }
    }
}
