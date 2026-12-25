import AegisCore
import XCTest

final class DistrictNetworkTests: XCTestCase {
    func testClosuresTiesAndRecovery() throws {
        let edges: [DistrictNetwork.Link] = [.init(1, 3), .init(3, 4), .init(1, 2), .init(2, 4)]
        for order in [edges, Array(edges.reversed())] {
            let graph = try DistrictNetwork(nodes: [1, 2, 3, 4], links: order)
            XCTAssertThrowsError(try graph.route(from: 1, to: 4, maximumVisits: 2)) {
                XCTAssertEqual($0 as? DistrictNetwork.Failure, .exhausted)
            }
            XCTAssertEqual(try graph.route(from: 1, to: 4, closed: [.init(1, 2)], maximumVisits: 4), [1, 3, 4])
            XCTAssertNil(try graph.route(from: 4, to: 1, maximumVisits: 4))
            XCTAssertNil(try graph.route(from: 1, to: 4, closed: [.init(1, 2), .init(1, 3)], maximumVisits: 4))
            XCTAssertThrowsError(try graph.route(from: 1, to: 4, closed: [.init(4, 1)], maximumVisits: 4))
            XCTAssertEqual(try graph.route(from: 1, to: 4, maximumVisits: 4), [1, 2, 4])
        }
    }

    func testBoundedCyclicGraph() throws {
        XCTAssertThrowsError(try DistrictNetwork(nodes: [1, 1], links: []))
        XCTAssertThrowsError(try DistrictNetwork(nodes: [1], links: [.init(1, 2)]))
        XCTAssertThrowsError(try DistrictNetwork(nodes: Array(0...512), links: []))
        let nodes = Array(UInt64(0)..<512)
        let graph = try DistrictNetwork(nodes: nodes, links: nodes.map { .init($0, ($0 + 1) % 512) })
        XCTAssertEqual(try graph.route(from: 0, to: 511, maximumVisits: 512), nodes)
    }

    func testRelevanceAtCriticalAndPredictedBoundaries() throws {
        func period(_ distance: Double, _ next: Double, critical: Bool = false) throws -> UInt64 {
            try SimulationRelevance(id: 1, critical: critical, visible: false, distance: distance,
                predictedDistance: next, lastDetailTick: nil)
                .detailInterval(near: 2, regional: 8, regionalInterval: 4, distantInterval: 16)
        }
        XCTAssertEqual(try period(100, 100, critical: true), 1)
        XCTAssertEqual(try period(100, 2), 1)
        XCTAssertEqual(try period(8, 9), 4)
        XCTAssertEqual(try period(9, 100), 16)
        XCTAssertThrowsError(try period(1, .nan))
    }
}

final class DistrictSupplyTests: XCTestCase {
    func testPriorityConservationRotationAndExhaustion() throws {
        let requests: [DistrictSupply.Request] = [
            .init(id: 2, units: 4), .init(id: 1, units: 4), .init(id: 0, units: 2, priority: 1)]
        let first = try DistrictSupply.allocate(units: 5, requests: requests)
        XCTAssertEqual(first.grants, [0: 2, 1: 3])
        XCTAssertEqual(first.remaining, 0)
        let second = try DistrictSupply.allocate(units: 5, requests: requests.reversed(), after: first.lastServed)
        XCTAssertEqual(second.grants, [0: 2, 2: 3])
        XCTAssertEqual(try DistrictSupply.allocate(units: 0, requests: requests, after: 2).lastServed, 2)
        XCTAssertEqual(try DistrictSupply.allocate(units: .max, requests: requests).remaining, Int.max - 10)
        XCTAssertThrowsError(try DistrictSupply.allocate(units: 1, requests: requests + requests))
        XCTAssertThrowsError(try DistrictSupply.allocate(units: 1, requests: [.init(id: 1, units: -1)]))
        XCTAssertThrowsError(try DistrictSupply.allocate(units: 1, requests: (0...256).map { .init(id: UInt64($0), units: 1) }))
    }
}
