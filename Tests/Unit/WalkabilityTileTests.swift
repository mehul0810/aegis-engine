@testable import AegisCore
import XCTest

final class WalkabilityTileTests: XCTestCase {
    func testRejectsUnsupportedVersionInvalidShapeAndOversizedTile() {
        XCTAssertNil(WalkabilityTile(version: 2, width: 1, height: 1, walkable: [true]))
        for (width, height) in [(0, 0), (-1, 1), (1, -1), (Int.max, 2), (2, Int.max),
                                (WalkabilityTile.maximumCellCount + 1, 1), (1, 1)] {
            XCTAssertNil(WalkabilityTile(version: 1, width: width, height: height, walkable: []))
        }
        XCTAssertNil(WalkabilityTile(version: 1, width: 1, height: 1, walkable: [true, false]))
        let overLimit = WalkabilityTile.maximumCellCount + 1
        XCTAssertNil(WalkabilityTile(version: 1, width: overLimit, height: 1,
                                     walkable: Array(repeating: true, count: overLimit)))
    }

    func testEqualLengthDetoursUseFixedNeighborOrderInBothDirections() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 3, walkable: [
            true, true,  true,
            true, false, true,
            true, true,  true
        ]))
        XCTAssertEqual(tile.route(from: [0, 1], to: [2, 1], maximumExpansions: 9),
                       .path([[0, 1], [0, 2], [1, 2], [2, 2], [2, 1]]))
        XCTAssertEqual(tile.route(from: [2, 1], to: [0, 1], maximumExpansions: 9),
                       .path([[2, 1], [2, 2], [1, 2], [0, 2], [0, 1]]))
    }

    func testEndpointsAreCheckedEvenWithZeroBudget() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 1,
                                                 walkable: [true, true, false]))
        for outside: WalkabilityTile.Cell in [[-1, 0], [3, 0], [0, 1], [.max, .min]] {
            XCTAssertEqual(tile.route(from: outside, to: [0, 0], maximumExpansions: 0), .outsideTile)
            XCTAssertEqual(tile.route(from: [0, 0], to: outside, maximumExpansions: 0), .outsideTile)
        }
        XCTAssertEqual(tile.route(from: [0, 0], to: [0, 0], maximumExpansions: 0), .path([[0, 0]]))
        XCTAssertEqual(tile.route(from: [2, 0], to: [2, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [0, 0], to: [2, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 0], maximumExpansions: 0), .unreachable)
        XCTAssertEqual(tile.route(from: [0, 0], to: [1, 0], maximumExpansions: 0), .outOfBudget)
    }

    func testDisconnectedIslandsNeverConnectAcrossRowEndsOrDiagonals() throws {
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: 3, height: 2, walkable: [
            false, true,  true,
            true,  false, false
        ]))
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 1], maximumExpansions: 1), .outOfBudget)
        XCTAssertEqual(tile.route(from: [2, 0], to: [0, 1], maximumExpansions: 2), .unreachable)
    }

    func testMaximumLengthCorridorHonorsExactExpansionBudget() throws {
        let count = WalkabilityTile.maximumCellCount
        let tile = try XCTUnwrap(WalkabilityTile(version: 1, width: count, height: 1,
                                                 walkable: Array(repeating: true, count: count)))
        let goal = WalkabilityTile.Cell(count - 1, 0)
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: UInt(count - 2)), .outOfBudget)
        let expected = (0..<count).map { WalkabilityTile.Cell($0, 0) }
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: UInt(count - 1)), .path(expected))
        XCTAssertEqual(tile.route(from: [0, 0], to: goal, maximumExpansions: .max), .path(expected))
    }
}

extension WalkabilityTileTests {
    func testPortalAdmissionChecksVersionBoundsAndWalkability() {
        let seam = WorldSectorSeam(id: 1, neighborSectorID: 2)
        for cell: SIMD2<Int> in [[1, 1], [.max, 0], [0, -1], [2, 2]] {
            XCTAssertNil(SectorWalkability(version: 1, width: 3, height: 3,
                                            walkable: Array(repeating: true, count: 8) + [false],
                                            portals: [seam: cell]))
        }
        XCTAssertNil(SectorWalkability(version: 2, width: 1, height: 1, walkable: [true], portals: [:]))
    }

    func testGenerationBoundCorridorAcrossRebaseUnloadAndReplacement() throws {
        typealias Grid = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Grid>
        typealias Window = WorldSectorWindow<UInt64, Generation>
        var window = try XCTUnwrap(Window(maximumSectors: 4, maximumSectorBytes: 512, maximumResidentBytes: 2048))
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: [2, 1, 1]))
        func load(_ request: Window.Request) throws -> Generation {
            let id = request.id
            let portals: [WorldSectorSeam: Grid.Cell] = [
                .init(id: id, neighborSectorID: id - 1): [0, 0],
                .init(id: id + 1, neighborSectorID: id + 1): [1, 0]
            ]
            let manifest = try WorldSectorManifest(sectorID: id, generationID: request.generationID,
                origin: request.origin, localBounds: bounds, residentBytes: 512,
                seams: portals.keys.sorted { $0.id < $1.id })
            let grid = try XCTUnwrap(Grid(version: 1, width: 2, height: 1, walkable: [true, true], portals: portals))
            return try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 1),
                                  collision: .init(manifest: manifest, payload: 1),
                                  walkability: .init(manifest: manifest, payload: grid))
        }
        // Only the final three tiles of a procedural strip enter the window.
        for count: UInt64 in [3, 1_000_003] {
            let requests = try ((count - 2)...count).map { id in
                Window.Request(id: id, origin: try XCTUnwrap(WorldPosition(meters: [Double(id) * 2, 0, 0])),
                               residentBytes: 512, generationID: 1)
            }
            func admit(_ desired: [Window.Request]) throws {
                try window.reconcile(desired, validate: Generation.matches, load: load)
            }
            try admit(requests)
            let sectors = requests.map { Grid.Sector(id: $0.id, generationID: 1) }
            let seams = [count - 1, count]
            func query(_ budget: UInt) -> Grid.Result {
                Grid.route(in: window, through: sectors, seamIDs: seams, from: [0, 0], to: [1, 0],
                           maximumExpansions: budget)
            }
            let expected = sectors.map { Grid.Segment(sector: $0, cells: [[0, 0], [1, 0]]) }
            func discover(_ limit: Int = 3) -> Grid.Result {
                Grid.discover(in: window, from: sectors[0], cell: [0, 0], to: sectors[2], cell: [1, 0],
                              maximumRegions: limit, maximumExpansions: 5)
            }
            XCTAssertEqual(discover(2), .outOfBudget)
            XCTAssertEqual(discover(), .path(expected, expansions: 5))
            XCTAssertEqual(query(4), .outOfBudget)
            XCTAssertEqual(query(5), .path(expected, expansions: 5))
            XCTAssertEqual(Grid.route(in: window, through: sectors.reversed(), seamIDs: seams.reversed(),
                                      from: [1, 0], to: [0, 0], maximumExpansions: 5),
                           .path(sectors.reversed().map { .init(sector: $0, cells: [[1, 0], [0, 0]]) }, expansions: 5))
            XCTAssertEqual(Grid.route(in: window, through: sectors, seamIDs: [0, count],
                                      from: [0, 0], to: [1, 0], maximumExpansions: .max), .invalidCorridor)
            for i in [0, 2] {
                XCTAssertEqual(window.localOrigin(for: count, relativeTo: requests[i].origin,
                                                  maximumAxisOffsetMeters: 4), [Float(4 - 2 * i), 0, 0])
                XCTAssertEqual(query(5), .path(expected, expansions: 5))
            }
            try admit([requests[0], requests[2]])
            XCTAssertEqual(query(5), .unavailable)
            XCTAssertEqual(discover(), .unavailable)
            let summaries = try requests.map {
                try XCTUnwrap(Grid.Summary(load($0), endpoints: [.zero, [1, 0]]))
            }
            func plan(_ input: [Grid.Summary], limit: Int = 3) -> Grid.Plan {
                Grid.plan(in: input, from: sectors[0], cell: .zero, to: sectors[2], cell: [1, 0],
                          maximumRegions: limit)
            }
            XCTAssertEqual(plan(summaries, limit: 2), .outOfBudget)
            XCTAssertEqual(plan(Array(repeating: summaries[0], count: 257)), .outOfBudget)
            XCTAssertEqual(plan(summaries + [summaries[1]]), .unavailable)
            XCTAssertEqual(plan([summaries[0], summaries[2]]), .unavailable)
            XCTAssertEqual(plan(summaries), plan(summaries.reversed()))
            XCTAssertNil(try Grid.Summary(load(requests[0]), endpoints: [[2, 0]]))
            XCTAssertNil(try Grid.Summary(load(requests[0]), endpoints: [.zero, .zero]))
            XCTAssertNil(try Grid.Summary(load(requests[0]), endpoints: Array(repeating: .zero, count: 65)))
            guard case let .corridor(itinerary) = plan(summaries) else { return XCTFail("missing corridor") }
            XCTAssertEqual(itinerary.sectors, sectors)
            XCTAssertEqual(itinerary.seamIDs, seams)
            func firstLeg() -> Grid.Result {
                itinerary.leg(in: window, at: 0, from: sectors[0], cell: .zero, maximumExpansions: 2)
            }
            XCTAssertEqual(firstLeg(), .unavailable)
            try admit(Array(requests.prefix(2)))
            var progress = Grid.Corridor.Traversal(itinerary)
            func blocked(_ expected: Grid.Corridor.Traversal.Step, budget: UInt = 0) {
                let step = progress.advance(in: window, from: sectors[0], cell: progress.cell,
                                            maximumExpansions: budget) { _, _ in
                    XCTFail("offered a blocked cell")
                    return false
                }
                XCTAssertEqual(step, expected)
                XCTAssertEqual(progress.index, 0)
            }
            blocked(.outOfBudget, budget: 1)
            XCTAssertEqual(progress.advance(in: window, from: sectors[0], cell: .zero,
                                            maximumExpansions: 2) { _, _ in false }, .waiting(expansions: 2))
            XCTAssertEqual(progress.cell, .zero)
            XCTAssertEqual(progress.advance(in: window, from: sectors[0], cell: .zero,
                                            maximumExpansions: 0) { _, _ in true }, .moved(expansions: 0))
            XCTAssertEqual(progress.cell, [1, 0])
            XCTAssertEqual(progress.advance(in: window, from: sectors[0], cell: .zero,
                                            maximumExpansions: 0) { _, _ in XCTFail(); return true }, .invalidCorridor)
            XCTAssertEqual(discover(), .unavailable)
            XCTAssertEqual(itinerary.leg(in: window, at: -1, from: sectors[0], cell: .zero,
                                         maximumExpansions: 2), .invalidCorridor)
            XCTAssertEqual(itinerary.leg(in: window, at: 0, from: sectors[1], cell: .zero,
                                         maximumExpansions: 2), .invalidCorridor)
            XCTAssertEqual(itinerary.leg(in: window, at: 0, from: sectors[0], cell: .zero,
                                         maximumExpansions: 1), .outOfBudget)
            XCTAssertEqual(firstLeg(), .path([expected[0], .init(sector: sectors[1], cells: [.zero])], expansions: 2))
            XCTAssertEqual(itinerary.leg(in: window, at: 1, from: sectors[1], cell: .zero,
                                         maximumExpansions: 2), .unavailable)
            try admit(Array(requests.suffix(2)))
            blocked(.unavailable)
            XCTAssertEqual(firstLeg(), .unavailable)
            XCTAssertEqual(itinerary.leg(in: window, at: 1, from: sectors[1], cell: [1, 0],
                                         maximumExpansions: 2), .invalidCorridor)
            XCTAssertEqual(itinerary.leg(in: window, at: 1, from: sectors[1], cell: .zero, maximumExpansions: 2),
                           .path([expected[1], .init(sector: sectors[2], cells: [.zero])], expansions: 2))
            try admit([requests[2]])
            XCTAssertEqual(itinerary.leg(in: window, at: 2, from: sectors[2], cell: .zero,
                                         maximumExpansions: 1), .path([expected[2]], expansions: 1))
            try admit([requests[0], requests[2]])
            let replacement = Window.Request(id: count - 1, origin: requests[1].origin, residentBytes: 512, generationID: 2)
            // Generic windows allow unchecked loads. Neither the payload nor
            // the resident key alone is sufficient to establish identity.
            try window.reconcile([requests[0], replacement, requests[2]]) { _ in try load(requests[1]) }
            blocked(.unavailable)
            XCTAssertEqual(query(5), .unavailable)
            XCTAssertEqual(firstLeg(), .unavailable)
            try admit([requests[0], requests[2]])
            try admit(requests + [replacement])
            blocked(.unavailable)
            XCTAssertEqual(discover(), .unavailable)
            XCTAssertEqual(query(5), .unavailable)
            XCTAssertEqual(firstLeg(), .unavailable)
            try admit([requests[0], replacement, requests[2]])
            blocked(.unavailable)
            XCTAssertEqual(query(5), .unavailable)
            XCTAssertEqual(firstLeg(), .unavailable)
            var updated = sectors
            updated[1] = .init(id: count - 1, generationID: 2)
            XCTAssertEqual(discover(), .path(updated.map { .init(sector: $0, cells: [[0, 0], [1, 0]]) }, expansions: 5))
            XCTAssertEqual(Grid.route(in: window, through: updated, seamIDs: seams,
                                      from: [0, 0], to: [1, 0], maximumExpansions: 5),
                           .path(updated.map { .init(sector: $0, cells: [[0, 0], [1, 0]]) }, expansions: 5))
            XCTAssertEqual(Grid.route(in: window, through: Array(repeating: sectors[0], count: 66),
                                      seamIDs: [], from: .zero, to: .zero, maximumExpansions: .max), .outOfBudget)
            try admit(requests)
            enum Refusal: Error { case occupied }
            XCTAssertThrowsError(try progress.advance(in: window, from: sectors[0], cell: [1, 0],
                                                      maximumExpansions: 0) { _, _ in throw Refusal.occupied })
            XCTAssertEqual(progress.index, 0)
            XCTAssertEqual(progress.cell, [1, 0])
            XCTAssertEqual(progress.advance(in: window, from: sectors[0], cell: [1, 0],
                                            maximumExpansions: 0) { sector, cell in
                sector == sectors[1] && cell == .zero
            }, .moved(expansions: 0))
            XCTAssertEqual(progress.index, 1)
        }
    }
}

extension WalkabilityTileTests {
    func testDisconnectedDistrictCanExitAndReturnByAnotherPortal() throws {
        try checkBypass(geometry: false)
        try checkBypass(geometry: true)
    }

    private func checkBypass(geometry: Bool) throws {
        typealias Grid = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Grid>
        typealias Window = WorldSectorWindow<UInt64, Generation>
        var window = try XCTUnwrap(Window(maximumSectors: 2, maximumSectorBytes: 256, maximumResidentBytes: 512))
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: [3, 1, 1]))
        let requests = try [1, 2].map { id in
            Window.Request(id: UInt64(id), origin: try XCTUnwrap(WorldPosition(meters: [0,0,Double(id)])),
                           residentBytes: 256, generationID: 1)
        }
        try window.reconcile(requests, validate: Generation.matches) { request in
            let seams = [1,2].map { WorldSectorSeam(id: UInt64($0), neighborSectorID: 3 - request.id) }
            let manifest = try WorldSectorManifest(sectorID: request.id, generationID: 1, origin: request.origin,
                                                    localBounds: bounds, residentBytes: 256, seams: seams)
            let portals: [WorldSectorSeam: Grid.Cell] = [seams[0]: .zero, seams[1]: [2,0]]
            let grid: Grid
            if geometry {
                let wall = Bounds([0.45, -0.1], [0.55, 0.1])
                let local = try XCTUnwrap(NPCNavigationGrid(revision: 1, width: 3, height: 1,
                    origin: .zero, spacing: 1, clearance: 0.1, obstacles: request.id == 1 ? [wall] : [], blockers: []))
                grid = try XCTUnwrap(Grid(grid: local, portals: portals))
            } else {
                grid = try XCTUnwrap(Grid(version: 1, width: 3, height: 1,
                    walkable: [true, request.id == 2, true], portals: portals))
            }
            return try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: grid))
        }
        let a = Grid.Sector(id: 1, generationID: 1)
        let b = Grid.Sector(id: 2, generationID: 1)
        let home = try XCTUnwrap(window.payload(for: 1))
        let bypass = try XCTUnwrap(window.payload(for: 2))
        let summaries = try [XCTUnwrap(Grid.Summary(home, endpoints: [.zero, [2, 0]])),
                             XCTUnwrap(Grid.Summary(bypass))]
        guard case let .corridor(path) = Grid.plan(in: summaries, from: a, cell: .zero,
            to: a, cell: [2, 0], maximumRegions: 3) else { return XCTFail("missing bypass") }
        XCTAssertEqual(path.sectors, [a, b, a])
        XCTAssertEqual(path.seamIDs, [1, 2])
        var progress = Grid.Corridor.Traversal(path)
        for (index, cost) in [UInt(1), 3, 0, 0].enumerated() {
            let step = progress.advance(in: window, from: progress.sector, cell: progress.cell,
                                        maximumExpansions: cost) { sector, cell in
                XCTAssertEqual(sector, index == 3 ? a : b)
                XCTAssertEqual(cell, [min(index, 2), 0])
                return true
            }
            XCTAssertEqual(step, .moved(expansions: cost))
        }
        XCTAssertTrue(progress.isAtGoal)
        XCTAssertEqual(progress.advance(in: window, from: a, cell: [2, 0],
                                        maximumExpansions: 0) { _, _ in XCTFail(); return true }, .arrived)
        XCTAssertEqual(Grid.plan(in: summaries, from: a, cell: .zero, to: b, cell: .zero,
                                 maximumRegions: 3), .unavailable)
        XCTAssertEqual(Grid.discover(in: window, from: a, cell: .zero, to: a, cell: [2,0],
                                     maximumRegions: 3, maximumExpansions: 4),
            .path([.init(sector: a, cells: [.zero]), .init(sector: b, cells: [.zero, [1,0], [2,0]]),
                   .init(sector: a, cells: [[2,0]])], expansions: 4))
    }
}

extension WalkabilityTileTests {
    func testSummaryLimitAndDeterministicReciprocalLinks() throws {
        typealias Grid = SectorWalkability
        typealias Generation = WorldSectorGeneration<Int, Int, Grid>
        let bounds = try XCTUnwrap(WorldSectorLocalBounds(minimum: .zero, maximum: [1, 1, 1]))
        func summary(_ id: UInt64, neighbors: [UInt64]) throws -> Grid.Summary {
            let seams = neighbors.flatMap { other in
                [9, 3].map { WorldSectorSeam(id: UInt64($0), neighborSectorID: other) }
            }
            let manifest = try WorldSectorManifest(sectorID: id, generationID: 1,
                origin: try XCTUnwrap(WorldPosition(meters: [Double(id), 0, 0])),
                localBounds: bounds, residentBytes: 128, seams: seams)
            let grid = try XCTUnwrap(Grid(version: 1, width: 1, height: 1, walkable: [true],
                portals: Dictionary(uniqueKeysWithValues: seams.map { ($0, Grid.Cell.zero) })))
            let generation = try Generation(manifest: manifest, render: .init(manifest: manifest, payload: 0),
                collision: .init(manifest: manifest, payload: 0), walkability: .init(manifest: manifest, payload: grid))
            return try XCTUnwrap(Grid.Summary(generation, endpoints: [.zero]))
        }
        func plan(_ summaries: [Grid.Summary], end: UInt64) -> Grid.Plan {
            Grid.plan(in: summaries, from: .init(id: 1, generationID: 1), cell: .zero,
                      to: .init(id: end, generationID: 1), cell: .zero, maximumRegions: 256)
        }
        let strip = try (1...66).map { raw -> Grid.Summary in
            let id = UInt64(raw)
            return try summary(id, neighbors: [id + 1, id - 1])
        }
        guard case let .corridor(route) = plan(strip.reversed(), end: 65) else { return XCTFail("65 sectors") }
        XCTAssertEqual(route.sectors.count, 65)
        XCTAssertEqual(route.seamIDs, Array(repeating: 3, count: 64))
        XCTAssertEqual(plan(strip, end: 66), .outOfBudget)
        let oneWay = try [summary(1, neighbors: [2]), summary(2, neighbors: [])]
        XCTAssertEqual(plan(oneWay, end: 2), .unreachable)
        let diamond = try [summary(1, neighbors: [3, 2]), summary(3, neighbors: [4, 1]),
                           summary(2, neighbors: [4, 1]), summary(4, neighbors: [3, 2])]
        guard case let .corridor(shortest) = plan(diamond, end: 4) else { return XCTFail("diamond") }
        XCTAssertEqual(shortest.sectors.map(\.id), [1, 2, 4])
        XCTAssertEqual(plan(diamond.reversed(), end: 4), .corridor(shortest))
    }
}
