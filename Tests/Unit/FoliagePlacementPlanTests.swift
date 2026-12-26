import AegisCore
import XCTest

final class FoliagePlacementPlanTests: XCTestCase {
    private typealias Plan = FoliagePlacementPlan

    private func world(_ x: Double, _ y: Double, _ z: Double) throws -> WorldPosition {
        try XCTUnwrap(WorldPosition(meters: [x, y, z]))
    }

    private func weather(wind: Int = 1_000) throws -> EnvironmentWeather {
        try XCTUnwrap(EnvironmentWeather(windXCentimetersPerSecond: wind,
            windZCentimetersPerSecond: 0, rainPermille: 0, wetnessPermille: 0))
    }

    private func patch(first: Int64, count: Int) throws -> FoliagePatch {
        try FoliagePatch(seed: 7, firstCell: [first, -1], width: count, height: 1,
            mask: Array(repeating: .init(species: 2, densityPermille: 1000), count: count),
            species: [2], maximumInstances: count)
    }

    private func species(proxy: Bool = true) throws -> Plan.Species {
        try XCTUnwrap(Plan.Species(id: 2, nearMesh: 20, canopyMesh: 21, billboardMesh: 22,
            maximumBendMeters: 1, proxy: proxy ? Plan.ProxyShape(radius: 0.2, height: 3) : nil))
    }

    private func policy(retaining: Int = 1000, draws: Int = 100, proxies: Int = 100,
                        collision: Double = 10) throws -> Plan.Policy {
        try XCTUnwrap(Plan.Policy(nearDistance: 10, canopyDistance: 20, fadeDistance: 40, fadeWidth: 2,
            collisionDistance: collision, retainingPermille: retaining, maximumDraws: draws,
            maximumProxies: proxies))
    }

    func testAdjacentPartitionsAndEvictionKeepRootsAndWindIdentical() throws {
        let origin = try world(1e12, 10, -1e12)
        let profile = try species()
        func prepare(first: Int64, count: Int, anchor: WorldPosition, reference: Int64) throws -> Plan {
            try Plan(patch: patch(first: first, count: count), layer: 5, referenceCell: [reference, -1],
                anchor: anchor, spacingMeters: 1, species: [profile]) { _ in 0 }
        }
        let joined = try prepare(first: -4, count: 8, anchor: origin, reference: -4)
        let west = try prepare(first: -4, count: 4, anchor: origin, reference: -4)
        let eastOrigin = try XCTUnwrap(origin.offset(by: [4, 0, 0]))
        let east = try prepare(first: 0, count: 4, anchor: eastOrigin, reference: 0)
        let calm = try weather(wind: 0)
        let selection = try joined.select(viewer: origin, collisionObserver: origin,
            policy: policy(), weather: calm, elapsedMilliseconds: 0)
        let split = try [west, east].map {
            try $0.select(viewer: origin, collisionObserver: origin, policy: policy(),
                          weather: calm, elapsedMilliseconds: 0)
        }
        XCTAssertEqual(Set(selection.proxies.map(\.identity)), Set(split.flatMap(\.proxies).map(\.identity)))
        let byID = Dictionary(uniqueKeysWithValues: selection.draws.map { ($0.identity, $0.root) })
        for draw in split.flatMap(\.draws) {
            let root = try XCTUnwrap(byID[draw.identity])
            XCTAssertEqual(root.meters.x, draw.root.meters.x, accuracy: 0.001)
            XCTAssertEqual(root.meters.z, draw.root.meters.z, accuracy: 0.001)
        }

        typealias Window = WorldSectorWindow<UInt64, Plan>
        var window = try XCTUnwrap(Window(maximumSectors: 1, maximumSectorBytes: 4096,
                                         maximumResidentBytes: 4096))
        let request = Window.Request(id: 1, origin: origin, residentBytes: 4096, generationID: 3)
        var prior: Plan.Selection?
        for _ in 0..<2 {
            try window.reconcile([request]) { _ in
                try prepare(first: -4, count: 4, anchor: origin, reference: -4)
            }
            let loaded = try XCTUnwrap(window.payload(for: request))
            let selected = try loaded.select(viewer: origin, collisionObserver: origin,
                policy: policy(), weather: weather(), elapsedMilliseconds: 123)
            if let prior { XCTAssertEqual(prior, selected) }
            prior = selected
            try window.reconcile([]) { _ in throw Plan.Failure.invalidGround }
            XCTAssertNil(window.payload(for: request))
            XCTAssertEqual(window.residentBytes, 0)
        }
    }

    func testLodAndWindDoNotMoveRootsOrDropCollisionUnderVisualPressure() throws {
        let origin = try world(0, 0, 0)
        let tile = try Plan(patch: patch(first: 0, count: 1), layer: 1, referenceCell: [0, -1],
            anchor: origin, spacingMeters: 1, species: [species()]) { _ in 0 }
        let initial = try tile.select(viewer: origin, collisionObserver: origin,
            policy: policy(), weather: weather(wind: 0), elapsedMilliseconds: 0)
        let root = try XCTUnwrap(initial.draws.first?.root)
        XCTAssertEqual(initial.draws.map(\.mesh), [20])
        XCTAssertEqual(initial.proxies.count, 1)
        let camera = try XCTUnwrap(root.offset(by: [10, 0, 0]))
        let transition = try tile.select(viewer: camera, collisionObserver: origin,
            policy: policy(), weather: weather(), elapsedMilliseconds: 1_000)
        XCTAssertEqual(transition.draws.map(\.mesh), [20, 21])
        XCTAssertEqual(transition.draws.map(\.weight), [0.5, 0.5])
        XCTAssertTrue(transition.draws.allSatisfy { $0.root == root && $0.bendXZ.x > 0 })
        XCTAssertEqual(transition.proxies, initial.proxies)

        let limited = try tile.select(viewer: camera, collisionObserver: origin,
            policy: policy(draws: 1), weather: weather(), elapsedMilliseconds: 1_000)
        XCTAssertEqual(limited.draws.map(\.mesh), [21])
        XCTAssertEqual(limited.draws.map(\.weight), [1])
        XCTAssertEqual(limited.proxies, initial.proxies)
        let hidden = try tile.select(viewer: camera, collisionObserver: origin,
            policy: policy(retaining: 0, draws: 0), weather: weather(), elapsedMilliseconds: 1_000)
        XCTAssertTrue(hidden.draws.isEmpty)
        XCTAssertEqual(hidden.proxies, initial.proxies)
        XCTAssertThrowsError(try tile.select(viewer: camera, collisionObserver: origin,
            policy: policy(proxies: 0), weather: weather(), elapsedMilliseconds: 1_000)) {
            XCTAssertEqual($0 as? Plan.Failure, .proxyCapacity)
        }
        let far = try XCTUnwrap(root.offset(by: [39, 0, 0]))
        let fading = try tile.select(viewer: far, collisionObserver: nil, policy: policy(),
            weather: weather(), elapsedMilliseconds: 1_000)
        XCTAssertEqual(fading.draws.map(\.mesh), [22])
        XCTAssertEqual(fading.draws.map(\.weight), [0.5])
        XCTAssertTrue(fading.proxies.isEmpty)
    }

    func testMergedResidentRosterSharesBudgetsAndRejectsDuplicateGeneration() throws {
        let origin = try world(0, 0, 0)
        let profile = try species()
        func plan(first: Int64, count: Int, layer: UInt64) throws -> Plan {
            try Plan(patch: patch(first: first, count: count), layer: layer, referenceCell: [0, -1],
                anchor: origin, spacingMeters: 1, species: [profile]) { _ in 0 }
        }
        let west = try plan(first: 0, count: 2, layer: 1)
        let east = try plan(first: 2, count: 2, layer: 1)
        let all = try plan(first: 0, count: 4, layer: 1)
        let merged = try Plan.merging([east, west], maximumInstances: 4)
        XCTAssertEqual(merged.instanceCount, 4)
        let budget = try policy(draws: 2, proxies: 4)
        let calm = try weather(wind: 0)
        let reference = try all.select(viewer: origin, collisionObserver: origin, policy: budget,
                                       weather: calm, elapsedMilliseconds: 1)
        XCTAssertEqual(try merged.select(viewer: origin, collisionObserver: origin, policy: budget,
                                         weather: calm, elapsedMilliseconds: 1), reference)
        XCTAssertThrowsError(try merged.select(viewer: origin, collisionObserver: origin,
            policy: policy(draws: 0, proxies: 3), weather: calm, elapsedMilliseconds: 1)) {
            XCTAssertEqual($0 as? Plan.Failure, .proxyCapacity)
        }
        XCTAssertThrowsError(try Plan.merging([west, east], maximumInstances: 3))
        XCTAssertThrowsError(try Plan.merging([west, west]))

        let secondLayer = try plan(first: 0, count: 2, layer: 2)
        let layers = try Plan.merging([secondLayer, west])
        let reversed = try Plan.merging([west, secondLayer])
        let tight = try policy(draws: 1)
        XCTAssertEqual(try layers.select(viewer: origin, collisionObserver: origin, policy: tight,
                                         weather: calm, elapsedMilliseconds: 1),
                       try reversed.select(viewer: origin, collisionObserver: origin, policy: tight,
                                           weather: calm, elapsedMilliseconds: 1))
    }

    func testInvalidGroundSpeciesAndExtremeCellOffsetsAreRejected() throws {
        let origin = try world(0, 0, 0)
        let profile = try species()
        let near = try patch(first: 0, count: 1)
        XCTAssertThrowsError(try Plan(patch: near, layer: 1, referenceCell: [0, -1],
            anchor: origin, spacingMeters: 1, species: [profile]) { _ in .nan })
        let unmatched = try XCTUnwrap(Plan.Species(id: 99, nearMesh: 1, canopyMesh: nil,
            billboardMesh: nil, maximumBendMeters: 0, proxy: nil))
        XCTAssertThrowsError(try Plan(patch: near, layer: 1, referenceCell: [0, -1],
            anchor: origin, spacingMeters: 1, species: [unmatched]) { _ in 0 })
        let extreme = try patch(first: Int64.max, count: 1)
        XCTAssertThrowsError(try Plan(patch: extreme, layer: 1, referenceCell: [Int64.min, -1],
            anchor: origin, spacingMeters: 1, species: [profile]) { _ in 0 })
        XCTAssertNil(Plan.Policy(nearDistance: 10, canopyDistance: 11, fadeDistance: 40, fadeWidth: 2,
            collisionDistance: 10, retainingPermille: 1000, maximumDraws: 1, maximumProxies: 1))
    }
}
