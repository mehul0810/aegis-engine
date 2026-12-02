import XCTest
import AegisCore

final class SimulationTests: XCTestCase {
    func testScriptedWalkDriveAndExit() {
        var scene = StreetSimulation()
        func advance(_ count: Int, _ controls: Controls) {
            for _ in 0..<count { scene.advance(elapsed: StreetSimulation.fixedStep, controls: controls) }
        }
        advance(45, Controls(throttle: 1))
        XCTAssertGreaterThan(scene.snapshot.player.position.y, scene.snapshot.car.position.y)
        advance(12, Controls(interact: true))
        XCTAssertTrue(scene.snapshot.driving, "Holding interact must not exit again.")
        advance(360, Controls(throttle: 1))
        XCTAssertTrue(scene.snapshot.goalReached)
        advance(150, Controls())
        advance(1, Controls(interact: true))
        XCTAssertFalse(scene.snapshot.driving)
    }

    func testVehicleStopsAtWallAndCanReverseAfterContact() {
        let layout = StreetLayout(
            footprint: Bounds([-30, -30], [30, 30]),
            buildings: [Bounds([-10, -12], [10, -11.9])],
            playerStart: [0, 2], carStart: [0, 0], goal: [20, 20]
        )
        var scene = StreetSimulation(layout: layout)
        scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(interact: true))
        XCTAssertTrue(scene.snapshot.driving)
        for _ in 0..<300 {
            scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1))
        }
        XCTAssertEqual(scene.snapshot.speed, 0, accuracy: 0.0001)
        let stopped = scene.snapshot.car.position.y
        for _ in 0..<60 {
            scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: -1))
        }
        XCTAssertGreaterThan(scene.snapshot.car.position.y, stopped)
        XCTAssertLessThan(scene.snapshot.speed, 0)
    }

    func testPressIsRetainedUntilNextTick() {
        var scene = StreetSimulation()
        for _ in 0..<45 { scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: 1)) }
        scene.advance(elapsed: 0, controls: Controls(interact: true))
        scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls())
        XCTAssertTrue(scene.snapshot.driving)
    }

    func testRejectsInvalidDeltaAndAxisAndBoundsLongFrame() {
        var scene = StreetSimulation()
        let initial = scene.snapshot
        scene.advance(elapsed: .infinity, controls: Controls(throttle: 1))
        scene.advance(elapsed: -1, controls: Controls(throttle: 1))
        scene.advance(elapsed: StreetSimulation.fixedStep, controls: Controls(throttle: .nan, steer: .infinity))
        XCTAssertEqual(scene.snapshot, initial)
        scene.advance(elapsed: 60, controls: Controls(throttle: 1))
        XCTAssertGreaterThan(scene.snapshot.player.position.y, 6.5)
        XCTAssertLessThan(scene.snapshot.player.position.y, initial.player.position.y)
    }

    func testFixedRateIsIndependentOfRenderCadence() {
        var a = StreetSimulation()
        var b = StreetSimulation()
        for _ in 0..<60 { a.advance(elapsed: 1.0 / 60.0, controls: Controls(throttle: 0.5, steer: 0.1)) }
        for _ in 0..<30 { b.advance(elapsed: 1.0 / 30.0, controls: Controls(throttle: 0.5, steer: 0.1)) }
        XCTAssertEqual(a.snapshot, b.snapshot)
    }

    func testFrameStatisticsUseNearestRanksAndRejectInvalidSamples() throws {
        let stats = try XCTUnwrap(FrameStatistics(milliseconds: (1...100).reversed().map(Double.init)))
        XCTAssertEqual(stats.medianMilliseconds, 50)
        XCTAssertEqual(stats.p95Milliseconds, 95)
        XCTAssertEqual(stats.p99Milliseconds, 99)
        XCTAssertEqual(stats.overBudget, 67)
        XCTAssertNil(FrameStatistics(milliseconds: []))
        XCTAssertNil(FrameStatistics(milliseconds: [.nan]))
    }
}
