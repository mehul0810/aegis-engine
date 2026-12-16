import AegisCore
import XCTest

final class GraphicsRouteTests: XCTestCase {
    private func environment(queue: TechniqueCatalog.Fact = .available) -> TechniqueCatalog.Environment {
        .init(engineRevision: "engine", workloadID: "scene", hardwareScopeID: "hardware",
              apiAvailability: ["metal4.sdk": .available, "metal4.os": .available,
                                "metalfx.spatial.api": .available, "metalfx.temporal.api": .available,
                                "metalfx.spatial.metal4.api": .available],
              deviceAvailability: .available,
              deviceSupport: ["metal4.family": .supported, "metal4.command_queue": .supported,
                              "metalfx.spatial": .supported, "metalfx.temporal": .supported,
                              "metalfx.spatial.metal4": .supported],
              commandQueueAvailability: queue, resourceAvailability: [:])
    }

    private func evidence(_ benefit: Double, _ cost: Double, revision: String = "engine")
        -> TechniqueCatalog.Measurement {
        .init(engineRevision: revision, workloadID: "scene", hardwareScopeID: "hardware",
              cost: cost, benefit: benefit)!
    }

    func testNoAutomaticUpgradeOnHardwareSupportAlone() {
        let result = GraphicsRoute.select(environment: environment(queue: .unknown),
            available: [.metal4Native, .spatial],
            measurements: [.metal4Native: evidence(10, 2), .spatial: evidence(5, 2, revision: "old"),
                           .temporal: evidence(7, 2)])
        XCTAssertEqual(result.route, .native)
        XCTAssertEqual(result.rejections[.metal4Native], .unsupported)
        XCTAssertEqual(result.rejections[.spatial], .unqualified)
        XCTAssertEqual(result.rejections[.temporal], .missingResources)
    }

    func testMeasuredPreferenceAndQueueFallback() {
        let routes = Set(GraphicsRoute.allCases)
        let measurements: [GraphicsRoute: TechniqueCatalog.Measurement] = [
            .metal4Native: evidence(0, 1), .metal4Spatial: evidence(5, 2),
            .metal4Temporal: evidence(10, 2), .temporal: evidence(5, 3), .spatial: evidence(3, 1)
        ]
        let result = GraphicsRoute.select(environment: environment(), available: routes,
                                          measurements: measurements)
        XCTAssertEqual(result.route, .metal4Spatial)
        XCTAssertEqual(result.rejections[.metal4Temporal], .unsupported)
        XCTAssertEqual(result.rejections[.metal4Native], .noBenefit)
        XCTAssertEqual(GraphicsRoute.select(environment: environment(queue: .failed),
            available: routes, measurements: measurements).route, .temporal)
        XCTAssertEqual(GraphicsRoute.select(environment: environment(), available: routes).route, .native)
    }
}
