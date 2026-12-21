import AegisCore
import XCTest

final class BoundaryPortalTests: XCTestCase {
    typealias Grid = SectorWalkability
    typealias Generation = WorldSectorGeneration<Int, Int, Grid>
    typealias Window = WorldSectorWindow<UInt64, Generation>

    func testReciprocalSweepsAndAlternativeSeam() throws {
        for rotated in [false, true] {
            try check(rotated: rotated, barrier: nil, expected: 1)
            for side: UInt64 in [1, 2] {
                try check(rotated: rotated, barrier: side, expected: 2)
                try check(rotated: rotated, barrier: side, alternate: false, expected: nil)
            }
        }
    }

    func testIncompatibleNeighborsFailClosed() throws {
        try check(offset: [0.125, 0, 0])
        try check(offset: [0, 0, 0.125])
        try check(offset: [0, 0.125, 0])
        try check(clearance: 0.125)
        try check(legacy: true)
        try check(floors: (-1e16, 1), heights: (1e16, 0))
        try check(floors: (0, 1e16), heights: (1e16, 1))
        try check(floors: (-1e16, 0), heights: (1e16, 0), expected: 1)
        try check(corner: true)
    }

    private func check(rotated: Bool = false, barrier: UInt64? = nil, alternate: Bool = true,
                       offset: SIMD3<Double> = .zero, clearance: Float = 0.25,
                       legacy: Bool = false, floors: (Double, Double) = (0, 0),
                       heights: (Double, Double) = (0, 0), corner: Bool = false, expected: UInt64? = nil) throws {
        func cell(_ x: Int, _ z: Int) -> Grid.Cell { rotated ? [z, x] : [x, z] }
        let origin = try XCTUnwrap(WorldPosition(meters: [1e12, heights.0, -1e12]))
        let shift: SIMD3<Double> = rotated ? [0, 0, 2] : [2, 0, 0]
        let other = try XCTUnwrap(WorldPosition(meters: SIMD3(1e12, heights.1, -1e12) + shift + offset))
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 512, maximumResidentBytes: 1024))
        let requests = [Window.Request(id: 1, origin: origin, residentBytes: 512),
                        Window.Request(id: 2, origin: other, residentBytes: 512)]
        try window.reconcile(requests, validate: Generation.matches) { request in
            let first = request.id == 1
            let floor = first ? floors.0 : floors.1
            let bounds = try XCTUnwrap(WorldSectorLocalBounds(
                minimum: [0, floor, corner && !first ? 0.5 : 0],
                maximum: [2, floor + 2, corner && first ? 0.5 : 2]))
            let side: Grid.Side = rotated ? (first ? .highZ : .lowZ) : (first ? .highX : .lowX)
            let seams = (1...(alternate ? 2 : 1)).map {
                WorldSectorSeam(id: UInt64($0), neighborSectorID: 3 - request.id)
            }
            let manifest = try WorldSectorManifest(sectorID: request.id, generationID: 0,
                origin: request.origin, localBounds: bounds, residentBytes: 512, seams: seams)
            // Only one side knows this wall. Both centres are clear. The
            // footprint just touches it between centres at the first seam.
            let x: Float = first ? 1.875 : 0.125
            let point: SIMD2<Float> = rotated ? [0.75, x] : [x, 0.75]
            let grid = try XCTUnwrap(NPCNavigationGrid(revision: 0, width: 2, height: 2,
                origin: [0.5, 0.5], spacing: 1, clearance: corner ? 0 : (first ? 0.25 : clearance),
                obstacles: barrier == request.id ? [Bounds(point, point)] : [], blockers: []))
            let portals = Dictionary(uniqueKeysWithValues: seams.map {
                ($0, cell(first ? 1 : 0, Int($0.id) - 1))
            })
            let payload = try XCTUnwrap(legacy && !first ? Grid(grid: grid, portals: portals) :
                Grid(grid: grid, boundaryPortals: portals.mapValues { ($0, side) }))
            return try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: payload))
        }
        let a = Grid.Sector(id: 1, generationID: 0), b = Grid.Sector(id: 2, generationID: 0)
        let start = cell(1, 0), end = cell(0, 0)
        let summaries = try [XCTUnwrap(Grid.Summary(XCTUnwrap(window.payload(for: 1)), endpoints: [start])),
                             XCTUnwrap(Grid.Summary(XCTUnwrap(window.payload(for: 2)), endpoints: [end]))]
        for (from, to, entry, exit) in [(a, b, start, end), (b, a, end, start)] {
            let planned = Grid.plan(in: summaries, from: from, cell: entry, to: to, cell: exit, maximumRegions: 2)
            let live = Grid.discover(in: window, from: from, cell: entry, to: to, cell: exit,
                                     maximumRegions: 2, maximumExpansions: 8)
            let direct = Grid.route(in: window, through: [from, to], seamIDs: [1],
                                    from: entry, to: exit, maximumExpansions: 8)
            if expected != 1 { XCTAssertEqual(direct, .invalidCorridor) }
            guard let expected else {
                XCTAssertEqual(planned, .unreachable)
                XCTAssertEqual(live, .unreachable)
                continue
            }
            guard case let .corridor(path) = planned, case let .path(segments, cost) = live else {
                return XCTFail("missing reciprocal crossing")
            }
            XCTAssertEqual(path.seamIDs, [expected])
            XCTAssertEqual(cost, expected == 1 ? 1 : 3)
            XCTAssertEqual(segments.map { $0.cells.count }, expected == 1 ? [1, 1] : [2, 2])
        }
    }

    func testInvalidBoundaryAndFlagGridRefused() throws {
        let seam = WorldSectorSeam(id: 1, neighborSectorID: 2)
        let flags = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 1, height: 1, walkable: [true], blockers: []))
        XCTAssertNil(Grid(grid: flags, boundaryPortals: [seam: (.zero, .lowZ)]))
        let local = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 2, height: 2,
            origin: [0.5, 0.5], spacing: 1, clearance: 0.25, obstacles: [], blockers: []))
        XCTAssertNil(Grid(grid: local, boundaryPortals: [seam: (.zero, .highX)]))
        XCTAssertNil(Grid(grid: local, boundaryPortals: [seam: ([.max, 0], .lowX)]))
    }
}
