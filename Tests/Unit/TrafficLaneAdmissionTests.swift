import AegisCore
import XCTest

final class TrafficLaneAdmissionTests: XCTestCase {
    private func car(_ id: UInt64, _ position: Double, _ speed: Double, lane: UInt32 = 0) -> TrafficNetwork.VehicleState {
        .init(id: id, laneID: lane, positionMeters: position, speedMPS: speed)
    }

    func testLargeTickCannotDriveThroughStopOrLead() {
        let original = [car(2, 10, 30), car(1, 20, 30)]
        var lane = original
        var reversed = Array(original.reversed())
        XCTAssertTrue(TrafficNetwork.stepLaneChecked(&lane, dt: 1, redStopPositionMeters: 25))
        XCTAssertTrue(TrafficNetwork.stepLaneChecked(&reversed, dt: 1, redStopPositionMeters: 25))
        XCTAssertEqual(lane, reversed)
        XCTAssertLessThanOrEqual(lane[0].positionMeters, 25)
        XCTAssertGreaterThanOrEqual(lane[0].positionMeters - lane[1].positionMeters, 4.5)
        XCTAssertEqual(lane[0].speedMPS, 0)
    }

    func testRejectedRosterLeavesCallerStateUnchanged() {
        for original in [
            [car(1, 0, 5), car(1, 10, 5)],
            [car(1, 0, 5), car(2, 10, 5, lane: 1)],
            [car(1, 0, 5), car(2, 1, 5)]
        ] {
            var lane = original
            XCTAssertFalse(TrafficNetwork.stepLaneChecked(&lane, dt: 0.1))
            XCTAssertEqual(lane, original)
        }
        var lane = [car(1, 0, 5)]
        let original = lane
        XCTAssertFalse(TrafficNetwork.stepLaneChecked(&lane, dt: .infinity))
        XCTAssertFalse(TrafficNetwork.stepLaneChecked(&lane, dt: 2))
        XCTAssertFalse(TrafficNetwork.stepLaneChecked(&lane, dt: 0.1, redStopPositionMeters: .nan))
        XCTAssertEqual(lane, original)
        XCTAssertTrue(TrafficNetwork.stepLaneChecked(&lane, dt: 0))
        XCTAssertEqual(lane, original)
    }

    func testSignalRejectsNonfiniteCycleAndWrapsLargeAcceptedDuration() throws {
        XCTAssertNil(TrafficNetwork.IntersectionSignal(greenDuration: .infinity))
        XCTAssertNil(TrafficNetwork.IntersectionSignal(greenDuration: .greatestFiniteMagnitude,
            yellowDuration: .greatestFiniteMagnitude))
        var signal = try XCTUnwrap(TrafficNetwork.IntersectionSignal(greenDuration: 10,
            yellowDuration: 2, redDuration: 10, pedestrianPhaseDuration: 5))
        signal.advance(3)
        signal.advance(.greatestFiniteMagnitude)
        XCTAssertTrue(signal.elapsed.isFinite)
        XCTAssertTrue((0..<signal.cycleDuration).contains(signal.elapsed))
    }
}
