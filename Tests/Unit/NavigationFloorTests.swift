import AegisCore
import XCTest

final class NavigationFloorTests: XCTestCase {
    typealias Cell = NPCDecision.Cell
    private struct Floor {
        var vertices: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        mutating func slab(_ x0: Float, _ z0: Float, _ x1: Float, _ z1: Float) {
            let i = UInt32(vertices.count)
            vertices += [[x0, 1, z0], [x0, 1, z1], [x1, 1, z0], [x1, 1, z1]]
            indices += [i, i+1, i+2, i+2, i+1, i+3]
        }

        func cook(_ width: Int = 3, _ height: Int = 1) -> NavigationFloor? {
            NavigationFloor(vertices: vertices, indices: indices, ceiling: 3, width: width, height: height,
                            origin: [0.5, 0.5], spacing: 1)
        }
    }

    private func map(_ floor: NavigationFloor, blockers: [Cell] = [], walls: [Bounds] = []) throws -> NPCNavigationGrid {
        try XCTUnwrap(NPCNavigationGrid(revision: 1, floor: floor, actorHeight: 1.75, clearance: 0.25,
                                        obstacles: walls, blockers: blockers))
    }

    private func route(_ grid: NPCNavigationGrid, start: Cell, goal: Cell) throws -> NPCDecision.Route {
        var mind = try XCTUnwrap(NPCDecision(memoryCapacity: 1, memoryTicks: 8, sightRadius: 5, cosHalfFOV: 0))
        return try mind.advance(tick: 1, observer: start, facing: [1, 0],
            stimuli: [.init(id: 1, cell: goal, visible: false, hearingRadius: 5, strength: 1)],
            grid: grid, routeExpansionBudget: 16, hasLineOfSight: { _, _ in false }, utility: { _, _ in 1 }).route
    }

    func testSharedAndSplitVerticesPreserveConnectivityButOneULPGapDoesNot() throws {
        for gap in [false, true] {
            var mesh = Floor()
            mesh.slab(0, 0, 1, 1)
            mesh.slab(gap ? Float(1).nextUp : 1, 0, 3, 1)
            let floor = try XCTUnwrap(mesh.cook())
            let grid = try map(floor)
            XCTAssertEqual(grid.footPosition(at: [0,0]), [0.5, 1, 0.5])
            XCTAssertEqual(grid.footPosition(at: [2,0]), [2.5, 1, 0.5])
            for path: [Cell] in [[[0,0], [1,0], [2,0]], [[2,0], [1,0], [0,0]]] {
                XCTAssertEqual(try route(grid, start: path[0], goal: path[2]), gap ? .unreachable : .path(path))
            }
            if !gap {
                let occupied = try map(floor, blockers: [[1, 0]])
                let wall = try map(floor, walls: [Bounds([1,0], [1,1])])
                for closed in [occupied, wall] {
                    XCTAssertEqual(try route(closed, start: .zero, goal: [2,0]), .unreachable)
                }
                XCTAssertEqual(try route(grid, start: .zero, goal: [2,0]), .path([[0,0], [1,0], [2,0]]))
            }
        }
    }

    func testEnclosedHoleMissesCentreButForcesDetour() throws {
        var mesh = Floor()
        let xs: [Float] = [0, 1.125, 1.25, 3], zs: [Float] = [0, 0.125, 0.25, 2]
        for i in 0..<3 {
            for j in 0..<3 where i != 1 || j != 1 {
                mesh.slab(xs[i], zs[j], xs[i+1], zs[j+1])
            }
        }
        let grid = try map(XCTUnwrap(mesh.cook(3, 2)))
        XCTAssertNil(grid.footPosition(at: [1,0]))
        XCTAssertEqual(try route(grid, start: .zero, goal: [2,0]), .path([[0,0], [0,1], [1,1], [2,1], [2,0]]))
    }

    func testSlantedPerimeterAndEmptySpace() throws {
        let triangle = Floor(vertices: [[0,1,0], [0,1,3.25], [3.25,1,0]], indices: [0,1,2])
        let grid = try map(XCTUnwrap(triangle.cook(4,4)))
        XCTAssertNotNil(grid.footPosition(at: [1,0]))
        XCTAssertNil(grid.footPosition(at: [1,1]))
        XCTAssertNil(grid.footPosition(at: [3,3]))
    }

    func testRoundedPortalDistanceCannotExtendFloor() throws {
        typealias Nav = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Nav>
        for gap in [Double(0x1p-56), 0] {
            let summaries = try [UInt64(1), 2].map { id -> Nav.Summary in
                let left = id == 1
                let x: Float = left ? -1 : 0
                var mesh = Floor()
                mesh.slab(x, 0, x+1, 1)
                let floor = try XCTUnwrap(NavigationFloor(vertices: mesh.vertices, indices: mesh.indices,
                    ceiling: 3, width: 1, height: 1, origin: [x+0.5, 0.5], spacing: 1))
                let seam = WorldSectorSeam(id: 1, neighborSectorID: 3-id)
                let grid = try map(floor)
                let nav = try XCTUnwrap(Nav(grid: grid, boundaryPortals: [seam: (.zero, left ? .highX : .lowX)]))
                let origin = try XCTUnwrap(WorldPosition(meters: [left ? 0 : gap, 0, 0]))
                let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: [Double(x), 0, 0],
                    maximum: [left ? gap : 1, 3, 1]))
                let m = try WorldSectorManifest(sectorID: id, generationID: 1, origin: origin,
                    localBounds: bounds, residentBytes: 512, seams: [seam])
                let generation = try Generation(manifest: m, render: .init(manifest: m, payload: 0),
                    collision: .init(manifest: m, payload: 0), walkability: .init(manifest: m, payload: nav))
                return try XCTUnwrap(Nav.Summary(generation, endpoints: [.zero]))
            }
            for i in 0...1 {
                let plan = Nav.plan(in: summaries, from: summaries[i].sector, cell: .zero,
                                    to: summaries[1-i].sector, cell: .zero, maximumRegions: 2)
                if gap == 0 {
                    guard case .corridor = plan else { return XCTFail("Aligned seam blocked") }
                } else {
                    XCTAssertEqual(plan, .unreachable)
                }
            }
        }
    }

    func testMalformedAndExcessiveWorkRefused() throws {
        var mesh = Floor()
        mesh.slab(0,0,3,1)
        for faces: [UInt32] in [[], [0,1], [0,0,1], [0,2,1], [0,1,.max], mesh.indices + mesh.indices] {
            XCTAssertNil(Floor(vertices: mesh.vertices, indices: faces).cook())
        }
        for height: Float in [.nan, .infinity, 1.25] {
            var changed = mesh
            changed.vertices[0].y = height
            XCTAssertNil(changed.cook())
        }
        XCTAssertNil(mesh.cook(.max, .max))
        XCTAssertNil(mesh.cook(4097))
        var patches = Floor()
        for i in 0..<64 { patches.slab(Float(i), 0, Float(i)+0.5, 1) }
        XCTAssertNotNil(patches.cook(64,64))
        patches.slab(65,0,66,1)
        XCTAssertNil(patches.cook(64,64))
    }
}
