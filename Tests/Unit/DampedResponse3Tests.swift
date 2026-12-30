import AegisCore
import XCTest

final class DampedResponse3Tests: XCTestCase {
    func testFrontContactSlidesAndReleasesWithoutStoredInwardSpeed() {
        var guide = DampedResponse3()
        XCTAssertTrue(guide.advance(toward: [1,2,-1], angularFrequency: 28, seconds: 1/60))
        let point = guide.value, speed = guide.velocity
        XCTAssertNil(guide.resolveFrontContact(minimumZ: .nan))
        XCTAssertEqual(guide.value, point)
        XCTAssertEqual(guide.velocity, speed)
        XCTAssertEqual(guide.resolveFrontContact(minimumZ: -0.001), true)
        XCTAssertEqual(guide.value, [point.x,point.y,-0.001])
        XCTAssertEqual(guide.velocity, [speed.x,speed.y,0])
        XCTAssertTrue(guide.advance(toward: .zero, angularFrequency: 28, seconds: 1/60))
        XCTAssertEqual(guide.resolveFrontContact(minimumZ: -0.001), false)
        let outward = guide.velocity.z
        XCTAssertGreaterThan(outward, 0)
        XCTAssertEqual(guide.resolveFrontContact(minimumZ: 0), true)
        XCTAssertEqual(guide.velocity.z, outward)
    }

    func testConstantTargetAgreesAcrossSplitSteps() {
        var oneStep = DampedResponse3()
        var split = DampedResponse3()
        let target: SIMD3<Float> = [2, -1, 0.25]
        XCTAssertTrue(oneStep.advance(toward: target, angularFrequency: 5, seconds: 0.4))
        for _ in 0..<40 {
            XCTAssertTrue(split.advance(toward: target, angularFrequency: 5, seconds: 0.01))
        }
        for axis in 0..<3 {
            XCTAssertEqual(split.value[axis], oneStep.value[axis], accuracy: 0.00001)
            XCTAssertEqual(split.velocity[axis], oneStep.velocity[axis], accuracy: 0.00001)
        }
    }

    func testReversalKeepsVelocityContinuousAndReturnsTowardTarget() {
        var response = DampedResponse3()
        XCTAssertTrue(response.advance(toward: [1, -1, 0.5], angularFrequency: 6, seconds: 0.2))
        let before = response
        XCTAssertTrue(response.advance(toward: [-1, 1, -0.5], angularFrequency: 6, seconds: 0))
        XCTAssertEqual(response.value, before.value)
        XCTAssertEqual(response.velocity, before.velocity)
        XCTAssertTrue(response.advance(toward: [-1, 1, -0.5], angularFrequency: 6, seconds: 0.00001))
        XCTAssertGreaterThan(response.velocity.x, 0)
        XCTAssertLessThan(abs(response.velocity.x - before.velocity.x), 0.001)
        XCTAssertTrue(response.advance(toward: [-1, 1, -0.5], angularFrequency: 6, seconds: 1))
        XCTAssertLessThan(response.value.x, 0)
        XCTAssertLessThan(response.velocity.x, 0)
    }

    func testRejectsInvalidInputsAndOverflowWithoutPartialMutation() {
        var response = DampedResponse3()
        XCTAssertTrue(response.advance(toward: [0.5, -0.2, 0.1], angularFrequency: 3, seconds: 0.1))
        let value = response.value, velocity = response.velocity
        let invalid: [(SIMD3<Float>, Float, Float)] = [
            ([.nan, 0, 0], 1, 1), ([0, .infinity, 0], 1, 1),
            ([0, 0, 0], 0, 1), ([0, 0, 0], -1, 1), ([0, 0, 0], .infinity, 1),
            ([0, 0, 0], 1, -.leastNonzeroMagnitude), ([0, 0, 0], 1, .nan),
            ([0, Float.greatestFiniteMagnitude, 0], Float.greatestFiniteMagnitude, 1e-38)
        ]
        for (target, frequency, seconds) in invalid {
            XCTAssertFalse(response.advance(toward: target, angularFrequency: frequency, seconds: seconds))
            XCTAssertEqual(response.value, value)
            XCTAssertEqual(response.velocity, velocity)
        }
    }

    func testVeryLongStepSettlesAtFiniteTarget() {
        var response = DampedResponse3()
        let target: SIMD3<Float> = [.greatestFiniteMagnitude, -.greatestFiniteMagnitude, 3]
        XCTAssertTrue(response.advance(toward: target, angularFrequency: .greatestFiniteMagnitude,
                                       seconds: .greatestFiniteMagnitude))
        XCTAssertEqual(response.value, target)
        XCTAssertEqual(response.velocity, .zero)
    }

    func testTinyFrequencyPreservesExistingPositionAgainstDistantTarget() {
        var response = DampedResponse3()
        XCTAssertTrue(response.advance(toward: [1, -1, 0.5], angularFrequency: 4, seconds: 100))
        let value = response.value
        XCTAssertTrue(response.advance(toward: [.greatestFiniteMagnitude, .greatestFiniteMagnitude, 0],
                                       angularFrequency: .leastNonzeroMagnitude, seconds: 1))
        XCTAssertEqual(response.value, value)
    }

    func testSettlingRetainsSmallNonzeroTargetAfterLargePosition() {
        var response = DampedResponse3()
        let extreme: SIMD3<Float> = [.greatestFiniteMagnitude, -.greatestFiniteMagnitude, 0]
        XCTAssertTrue(response.advance(toward: extreme, angularFrequency: 1, seconds: 200))
        let target: SIMD3<Float> = [1, -1e-20, 0.125]
        XCTAssertTrue(response.advance(toward: target, angularFrequency: 1, seconds: 200))
        XCTAssertEqual(response.value, target)
    }
}
