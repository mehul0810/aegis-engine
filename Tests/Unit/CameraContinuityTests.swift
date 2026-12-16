@testable import AegisCore
import simd
import XCTest

final class CameraContinuityTests: XCTestCase {
    func testLensRejectsPlayerIntersectionAndInvalidMeasurements() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.5,0,-0.5], upper: [0.5,2,0.5]))
        let p = SIMD3<Float>(1157,7,283)
        XCTAssertFalse(proxy.clears(eye: p + [0,1.7,0], anchor: p))
        XCTAssertFalse(proxy.clears(eye: p + [0.75,1,0], anchor: p, margin: 0.25))
        XCTAssertFalse(proxy.clears(eye: [0,0,.nan], anchor: p))
        XCTAssertFalse(proxy.clears(eye: .zero, anchor: p, margin: -1))
        XCTAssertTrue(proxy.clears(eye: p + [-2,1,0], anchor: p, margin: 0.25))
    }

    private func makeSolver() throws -> CameraContinuity {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2.1, -0.5], upper: [1, 3, 0]))
        let occluders = try XCTUnwrap(CameraOccluders([plate]))
        let walls = [Bounds([-2, -1], [-0.65, 1]), Bounds([0.65, -1], [2, 1])]
        return try XCTUnwrap(CameraContinuity(proxy: proxy, walls: walls, occluders: occluders,
                                               anticipation: 6.5, speed: 6))
    }

    func testDiagnosticsIdentifyWallAndFinalVisibleHoldWithoutChangingOutcome() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.2, 0, -0.2], upper: [0.2, 1.8, 0.2]))
        let walls = [Bounds([10, 10], [11, 11]), Bounds([-1, -6], [1, -5])]
        var traced = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: walls, occluders: .empty,
                                                    anticipation: 0, speed: 6, diagnosticsEnabled: true))
        var control = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: walls, occluders: .empty,
                                                     anticipation: 0, speed: 6))
        let anchor: SIMD3<Float> = [0, 0, 0]
        let target: SIMD3<Float> = [0, 1.53, 6]
        let eye: SIMD3<Float> = [0, 2.75, -4]
        let candidate: SIMD3<Float> = [0, 2.75, -5.5]
        XCTAssertEqual(traced.seed(eye: eye, anchor: anchor, target: target, aspect: 1),
                       control.seed(eye: eye, anchor: anchor, target: target, aspect: 1))
        let actual = traced.updateFramed(anchor: anchor, target: target, preferredEye: candidate, aspect: 1, elapsed: 0)
        let expected = control.updateFramed(anchor: anchor, target: target, preferredEye: candidate, aspect: 1, elapsed: 0)
        XCTAssertEqual(actual.placement, .blocked(heldEye: eye, proxySamplesVisible: true))
        XCTAssertEqual(actual.placement, expected.placement)
        XCTAssertEqual(actual.target, expected.target)
        XCTAssertNil(control.lastDiagnostic)
        let diagnostic = try XCTUnwrap(traced.lastDiagnostic)
        let first = try XCTUnwrap(diagnostic.rejections.first)
        XCTAssertEqual(first.stage, .candidate(0))
        XCTAssertEqual(first.reason, .eyeClearance(.wall(1)))
        XCTAssertEqual(first.eye, candidate)
        XCTAssertEqual(first.target, target)
        XCTAssertEqual(diagnostic.hold?.eye, eye)
        XCTAssertEqual(diagnostic.hold?.target, actual.target)
        XCTAssertEqual(diagnostic.hold?.proxySamplesVisible, true)
        XCTAssertLessThanOrEqual(diagnostic.rejections.count, CameraContinuity.Diagnostic.rejectionLimit)
        XCTAssertEqual(diagnostic.omittedRejections, 0)
        traced.reset()
        XCTAssertNil(traced.lastDiagnostic)
    }

    func testRejectedSeedReportsLimitingWallAndCameraOnlyBoxIndices() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.2, 0, -0.2], upper: [0.2, 1.8, 0.2]))
        let anchor: SIMD3<Float> = [0, 0, 0]
        let target: SIMD3<Float> = [0, 1.53, 6]
        let eye: SIMD3<Float> = [0, 2.75, -6]
        let walls = [Bounds([-1, -2], [1, -1]), Bounds([-1, -4], [1, -3]), Bounds([-1, -4], [1, -3])]
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: walls, occluders: .empty,
                                                    anticipation: 0, speed: 6, diagnosticsEnabled: true))
        XCTAssertEqual(solver.seed(eye: eye, anchor: anchor, target: target, aspect: 1), .noInitialView)
        XCTAssertEqual(solver.lastDiagnostic?.rejections.first?.stage, .seed)
        XCTAssertEqual(solver.lastDiagnostic?.rejections.first?.reason, .anchorLine(.wall(1)))
        XCTAssertNil(solver.lastDiagnostic?.hold)

        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2, -7], upper: [1, 4, -5]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var volumeSolver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                          anticipation: 0, speed: 6, diagnosticsEnabled: true))
        XCTAssertEqual(volumeSolver.seed(eye: eye, anchor: anchor, target: target, aspect: 1), .noInitialView)
        XCTAssertEqual(volumeSolver.lastDiagnostic?.rejections.first?.reason, .eyeClearance(.occluder(0)))
    }

    func testDoorwayEntryAndExitRemainBoundedClearAndVisible() throws {
        var solver = try makeSolver()
        var previous: SIMD3<Float>?
        // Start outdoors, cross the synthetic doorway, then return.
        let steps = Array(0...400) + Array((0..<400).reversed())
        for step in steps {
            let z = Float(7) - Float(step) * 0.02
            let anchor: SIMD3<Float> = [0, 0, z]
            let target: SIMD3<Float> = [0, 1.53, z + 6]
            let preferred: SIMD3<Float> = [0, 2.75, z - 4.7]
            let result = solver.update(anchor: anchor, target: target, preferredEye: preferred,
                                       aspect: 16 / 9, elapsed: 1 / 60)
            guard case let .tracking(eye) = result else {
                XCTFail("Expected a safe visible eye at step \(step): \(result)")
                return
            }
            if let previous {
                XCTAssertLessThanOrEqual(simd_distance(previous, eye), 0.10001)
                // Swept eye segment is outside the padded synthetic overhead box.
                XCTAssertTrue(min(previous.z, eye.z) > 0.15 || max(previous.z, eye.z) < -0.65
                              || max(previous.y, eye.y) < 1.95)
            }
            // All proxy corners must be below the plate or on its same side as the eye.
            XCTAssertTrue(max(eye.y, 1.815) < 2.1 || min(eye.z, z - 0.17) > 0
                          || max(eye.z, z + 0.17) < -0.5)
            let forward = simd_normalize(target - eye)
            let side = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(side, forward)
            for x: Float in [-0.275, 0.275] {
                for y: Float in [0, 1.815] {
                    for dz: Float in [-0.17, 0.17] {
                        let relative = SIMD3<Float>(x, y, z + dz) - eye
                        let depth = simd_dot(forward, relative)
                        XCTAssertGreaterThanOrEqual(depth, 0.08)
                        XCTAssertLessThanOrEqual(abs(simd_dot(up, relative)), depth * tan(Float.pi / 6))
                        XCTAssertLessThanOrEqual(abs(simd_dot(side, relative)), depth * tan(Float.pi / 6) * 16 / 9)
                    }
                }
            }
            previous = eye
        }
    }

    func testOutdoorResetAndElapsedClamp() throws {
        var solver = try makeSolver()
        let first = solver.update(anchor: [0, 0, 20], target: [0, 1.53, 26], preferredEye: [0, 2.75, 15.3],
                                  aspect: 16 / 9, elapsed: 1 / 60)
        XCTAssertEqual(first, .tracking(eye: [0, 2.75, 15.3]))
        XCTAssertEqual(solver.update(anchor: [0, 0, 19.9], target: [0, 1.53, 25.9], preferredEye: [0, 2.75, 15.2],
                                     aspect: 16 / 9, elapsed: 0),
                       .blocked(heldEye: [0, 2.75, 15.3], proxySamplesVisible: true))
        let moved = solver.update(anchor: [0, 0, 19], target: [0, 1.53, 25], preferredEye: [0, 2.75, 14.3],
                                  aspect: 16 / 9, elapsed: 10)
        guard case let .tracking(eye) = moved else { return XCTFail("Expected clamped tracking: \(moved)") }
        XCTAssertLessThanOrEqual(simd_distance(eye, [0, 2.75, 15.3]), 0.20001)
        solver.reset()
        XCTAssertEqual(solver.update(anchor: [0, 0, 19], target: [0, 1.53, 25], preferredEye: [0, 2.75, 14.3],
                                     aspect: 16 / 9, elapsed: 1 / 60), .tracking(eye: [0, 2.75, 14.3]))
    }

    func testValidatedSeedAvoidsAnOptInJumpAndRejectsUnsafeEye() throws {
        var solver = try makeSolver()
        let anchor: SIMD3<Float> = [0, 0, 5.5]
        let target: SIMD3<Float> = [0, 1.53, 11.5]
        let eye: SIMD3<Float> = [0, 2.75, 0.8]
        XCTAssertEqual(solver.seed(eye: eye, anchor: anchor, target: target, aspect: 16 / 9), .tracking(eye: eye))
        XCTAssertEqual(solver.seed(eye: eye, anchor: anchor, target: target, aspect: 16 / 9), .invalidInput)
        let result = solver.update(anchor: anchor, target: target, preferredEye: eye, aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(next) = result else { return XCTFail("Expected a bounded transition: \(result)") }
        XCTAssertLessThanOrEqual(simd_distance(eye, next), 0.10001)
        solver.reset()
        XCTAssertEqual(solver.seed(eye: [0, 2.75, 0], anchor: [0, 0, 0], target: [0, 1.53, 6], aspect: 16 / 9),
                       .noInitialView)
        // A rejected mid-session seed cannot silently become an unbounded new initial placement.
        XCTAssertEqual(solver.update(anchor: anchor, target: target, preferredEye: eye, aspect: 16 / 9, elapsed: 1 / 60),
                       .noInitialView)
        solver.reset()
        guard case let .tracking(initial) = solver.update(anchor: anchor, target: target, preferredEye: eye,
                                                           aspect: 16 / 9, elapsed: 1 / 60) else {
            return XCTFail("Expected a new initial placement after reset")
        }
        XCTAssertEqual(initial.y, 1.50645, accuracy: 0.00001)
    }

    func testInvalidConfigurationAndNoSafeInitialView() throws {
        XCTAssertNil(CameraVisibilityProxy(lower: [0, 0, 0], upper: [0, 1, 1]))
        XCTAssertNil(CameraVisibilityProxy(lower: [.nan, 0, 0], upper: [1, 1, 1]))
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-10, -10, -10], upper: [10, 10, 10]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        XCTAssertNotNil(CameraContinuity(proxy: proxy, walls: Array(repeating: Bounds([0, 0], [1, 1]), count: 128),
                                          occluders: occluders, anticipation: 6.5, speed: 6))
        XCTAssertNil(CameraContinuity(proxy: proxy, walls: Array(repeating: Bounds([0, 0], [1, 1]), count: 129),
                                       occluders: occluders, anticipation: 6.5, speed: 6))
        XCTAssertNil(CameraContinuity(proxy: proxy, walls: [], occluders: occluders, anticipation: .nan, speed: 6))
        XCTAssertNil(CameraContinuity(proxy: proxy, walls: [], occluders: occluders, anticipation: 6.5, speed: 0))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 6.5, speed: 6))
        XCTAssertEqual(solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                     aspect: 16 / 9, elapsed: 1 / 60), .noInitialView)
        XCTAssertEqual(solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                     aspect: 16 / 9, elapsed: -.infinity), .invalidInput)
        XCTAssertEqual(solver.update(anchor: [Float.greatestFiniteMagnitude, 0, 0], target: [0, 1.53, 6],
                                     preferredEye: [0, 2.75, -4.7], aspect: 16 / 9, elapsed: 1 / 60), .invalidInput)
        XCTAssertEqual(solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                     aspect: .nan, elapsed: 1 / 60), .invalidInput)
    }

    func testProxyBeyondFarPlaneIsNotReportedVisible() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: .empty,
                                                     anticipation: 0, speed: 6))
        XCTAssertEqual(solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -150],
                                     aspect: 16 / 9, elapsed: 1 / 60), .noInitialView)
    }

    func testBlockedRetainsOnlyPreviouslyClearEyeAndReportsVisibility() throws {
        var solver = try makeSolver()
        let first = solver.update(anchor: [0, 0, 20], target: [0, 1.53, 26], preferredEye: [0, 2.75, 15.3],
                                  aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(eye) = first else { return XCTFail("Expected initial eye") }
        let blocked = solver.update(anchor: [0, 2.5, -0.25], target: [0, 4.03, 5.75],
                                    preferredEye: [0, 5.25, -4.95], aspect: 16 / 9, elapsed: 1 / 60)
        XCTAssertEqual(blocked, .blocked(heldEye: eye, proxySamplesVisible: false))
    }

    func testSweptOccluderRoutesAroundBlockedDirectStep() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-0.1, 2.55, -5], upper: [0.1, 2.95, -4.5]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 0, speed: 20))
        let anchor: SIMD3<Float> = [0, 0, 0]
        let target: SIMD3<Float> = [0, 1.53, 6]
        let left: SIMD3<Float> = [-0.3, 2.75, -4.7]
        let right: SIMD3<Float> = [0.3, 2.75, -4.7]
        XCTAssertEqual(solver.update(anchor: anchor, target: target, preferredEye: left,
                                     aspect: 16 / 9, elapsed: 1 / 30), .tracking(eye: left))
        // Both endpoints can be selected after reset, but the direct step crosses the padded box.
        var endpoint = solver
        endpoint.reset()
        XCTAssertEqual(endpoint.update(anchor: anchor, target: target, preferredEye: right,
                                       aspect: 16 / 9, elapsed: 1 / 30), .tracking(eye: right))
        let result = solver.update(anchor: anchor, target: target, preferredEye: right,
                                   aspect: 16 / 9, elapsed: 1 / 30)
        guard case let .tracking(eye) = result else { return XCTFail("Expected a safe alternative: \(result)") }
        XCTAssertNotEqual(eye, right)
        XCTAssertLessThanOrEqual(simd_distance(left, eye), 20 / 30 + 0.00001)
        // At the padded box's left face, the chosen path has already descended below it.
        let t = (Float(-0.25) - left.x) / (eye.x - left.x)
        XCTAssertGreaterThanOrEqual(t, 0)
        XCTAssertLessThanOrEqual(t, 1)
        XCTAssertLessThan(left.y + (eye.y - left.y) * t, 2.4)
    }

    func testCenterOccluderIsNotMissedWhenCornersAreClear() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-0.025, 1.8, -2.4], upper: [0.025, 1.86, -2.3]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 0, speed: 6))
        let preferred: SIMD3<Float> = [0, 2.75, -4.7]
        let result = solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: preferred,
                                   aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(eye) = result else { return XCTFail("Expected a clear alternative: \(result)") }
        XCTAssertNotEqual(eye, preferred)
        XCTAssertLessThan(eye.y, 1.8)
    }

    func testHigherCandidateCanAvoidLowOccluder() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 0.7, -2.4], upper: [1, 1.7, -2.3]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 0, speed: 6))
        let result = solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                   aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(eye) = result else { return XCTFail("Expected a higher clear candidate: \(result)") }
        XCTAssertGreaterThan(eye.y, 3.5)
    }

    func testWiderCandidateCanAvoidBroadOccluder() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, -10, -2.4], upper: [1, 10, -2.3]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 0, speed: 6))
        let result = solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                   aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(eye) = result else { return XCTFail("Expected a wider clear candidate: \(result)") }
        XCTAssertGreaterThan(abs(eye.x), 2.9)
    }

    func testBoundedSearchCanReportNoInitialViewDespiteAnotherValidEye() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let box = try XCTUnwrap(CameraOccluders.Volume(lower: [-1.8, -10, -2.4], upper: [1.8, 10, -2.3]))
        let occluders = try XCTUnwrap(CameraOccluders([box]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: occluders,
                                                     anticipation: 0, speed: 6))
        let anchor: SIMD3<Float> = [0, 0, 0]
        let target: SIMD3<Float> = [0, 1.53, 6]
        XCTAssertEqual(solver.update(anchor: anchor, target: target, preferredEye: [0, 2.75, -4.7],
                                     aspect: 16 / 9, elapsed: 1 / 60), .noInitialView)
        // The bounded search is not exhaustive: a farther side eye can still be valid.
        let widerEye: SIMD3<Float> = [5, 1.50645, -4.7]
        XCTAssertEqual(solver.seed(eye: widerEye, anchor: anchor, target: target, aspect: 16 / 9),
                       .tracking(eye: widerEye))
    }

    func testSweptWalkingWallCannotBeCrossedBetweenClearEyes() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
        let wall = Bounds([-0.1, -5], [0.1, -4.5])
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [wall], occluders: .empty,
                                                     anticipation: 0, speed: 20))
        let anchor: SIMD3<Float> = [0, 0, 0]
        let target: SIMD3<Float> = [0, 1.53, 6]
        let left: SIMD3<Float> = [-0.3, 2.75, -4.7]
        let right: SIMD3<Float> = [0.3, 2.75, -4.7]
        XCTAssertEqual(solver.update(anchor: anchor, target: target, preferredEye: left,
                                     aspect: 16 / 9, elapsed: 1 / 30), .tracking(eye: left))
        var endpoint = solver
        endpoint.reset()
        XCTAssertEqual(endpoint.update(anchor: anchor, target: target, preferredEye: right,
                                       aspect: 16 / 9, elapsed: 1 / 30), .tracking(eye: right))
        var current = left
        for _ in 0..<4 {
            let result = solver.update(anchor: anchor, target: target, preferredEye: right,
                                       aspect: 16 / 9, elapsed: 1 / 30)
            guard case let .tracking(eye) = result else { return XCTFail("Expected a clear waypoint: \(result)") }
            let start = SIMD2<Float>(current.x, current.z)
            let end = SIMD2<Float>(eye.x, eye.z)
            XCTAssertEqual(FollowCamera.clearDistance(from: start, toward: end, blockers: [wall]),
                           simd_distance(start, end), accuracy: 0.00001)
            XCTAssertLessThanOrEqual(simd_distance(current, eye), 20 / 30 + 0.00001)
            current = eye
            if eye == right { break }
        }
        XCTAssertEqual(current, right)
    }

    func testOffsetProxyCannotBypassPlayerAnchorWallClearance() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [2, 0, -0.17], upper: [2.5, 1.815, 0.17]))
        let wall = Bounds([-0.1, -2], [0.1, -1])
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [wall], occluders: .empty,
                                                     anticipation: 0, speed: 6))
        // Rays to the offset proxy can skirt the wall; the player-anchor arm cannot.
        let result = solver.update(anchor: [0, 0, 0], target: [0, 1.53, 6], preferredEye: [0, 2.75, -4.7],
                                   aspect: 16 / 9, elapsed: 1 / 60)
        guard case let .tracking(eye) = result else { return XCTFail("Expected a clear alternative: \(result)") }
        let eyePlan = SIMD2<Float>(eye.x, eye.z)
        XCTAssertGreaterThan(abs(eye.x), 2.9)
        XCTAssertEqual(FollowCamera.clearDistance(from: eyePlan, toward: [0, 0], blockers: [wall]),
                       simd_length(eyePlan), accuracy: 0.00001)
    }
}

extension CameraContinuityTests {
    func testFramedHoldDoesNotMisreportPhysicalOcclusion() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.25, 0, -0.15], upper: [0.25, 1.8, 0.15]))
        let barrier = try XCTUnwrap(CameraOccluders.Volume(lower: [-3, -1, -1.1], upper: [3, 5, -0.9]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: try XCTUnwrap(CameraOccluders([barrier])),
                                                   anticipation: 6, speed: 6))
        let eye: SIMD3<Float> = [0, 2.75, 2.3]
        let target: SIMD3<Float> = [0, 1.53, 13]
        XCTAssertEqual(solver.seed(eye: eye, anchor: [0, 0, 7], target: target, aspect: 16/9), .tracking(eye: eye))
        let result = solver.updateFramed(anchor: [0, 0, -4], target: [0, 1.53, -10],
                                         preferredEye: [0, 2.75, 0.7], aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(result.placement, .blocked(heldEye: eye, proxySamplesVisible: false))
        XCTAssertNotNil(result.target)
        solver.reset()
        XCTAssertEqual(solver.updateFramed(anchor: [0, 0, -4], target: [0, 1.53, -10],
                                            preferredEye: [0, 2.75, 0.7], aspect: 16/9, elapsed: 1/60).placement,
                       .invalidInput)
    }

    func testAbruptTurnBoundsAimAndZeroElapsedHoldsDirection() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.25, 0, -0.15], upper: [0.25, 1.8, 0.15]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: .empty, anticipation: 0, speed: 6))
        let eye: SIMD3<Float> = [0, 2.75, -4.7]
        let initialTarget: SIMD3<Float> = [0, 1.53, 6]
        XCTAssertEqual(solver.seed(eye: eye, anchor: [0, 0, 0], target: initialTarget, aspect: 16/9), .tracking(eye: eye))
        let initialDirection = simd_normalize(initialTarget - eye)
        let result = solver.updateFramed(anchor: [0, 0, 0], target: [0, 1.53, -6],
                                         preferredEye: [0, 2.75, 4.7], aspect: 16/9, elapsed: 0)
        guard case let .blocked(held, visible) = result.placement else { return XCTFail("Expected held eye") }
        XCTAssertTrue(visible)
        XCTAssertEqual(held, eye)
        let direction = simd_normalize(try XCTUnwrap(result.target) - held)
        XCTAssertLessThan(simd_distance(direction, initialDirection), 0.00001)
        let next = solver.updateFramed(anchor: [0, 0, 0], target: [0, 1.53, -6],
                                       preferredEye: [0, 2.75, 4.7], aspect: 16/9, elapsed: 1/60)
        guard case let .blocked(nextEye, _) = next.placement else { return XCTFail("Expected held eye") }
        let nextDirection = simd_normalize(try XCTUnwrap(next.target) - nextEye)
        let angle = atan2(simd_length(simd_cross(direction, nextDirection)), simd_dot(direction, nextDirection))
        XCTAssertLessThanOrEqual(angle, CameraContinuity.maximumAimSpeed / 60 + 0.0001)
    }

    func testFramedHoldWithCoincidentTargetKeepsNondegenerateAim() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.25, 0, -0.15], upper: [0.25, 1.8, 0.15]))
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: .empty, anticipation: 0, speed: 6))
        let eye: SIMD3<Float> = [0, 2.75, -4.7]
        XCTAssertEqual(solver.seed(eye: eye, anchor: [0, 0, 0], target: [0, 1.53, 6], aspect: 16/9), .tracking(eye: eye))
        let result = solver.updateFramed(anchor: [0, 0, 0], target: eye, preferredEye: eye, aspect: 16/9, elapsed: 0)
        XCTAssertNotNil(result.target)
        XCTAssertGreaterThan(simd_distance(try XCTUnwrap(result.target), eye), 0.9)
    }
}

extension CameraContinuityTests {
    func testApproachWithBarrierBehindEyeReportsUnframedInsteadOfCrossing() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.25, 0, -0.15], upper: [0.25, 1.8, 0.15]))
        let wall = Bounds([-8, -5.2], [8, -4.9])
        var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [wall], occluders: .empty,
                                                   anticipation: 6, speed: 6))
        let eye: SIMD3<Float> = [0, 1.5, -4.7]
        XCTAssertEqual(solver.seed(eye: eye, anchor: [0, 0, 0], target: [0, 1.53, 6], aspect: 16/9), .tracking(eye: eye))
        var previous = eye
        var unframed = 0
        for step in 0...175 {
            let z = -Float(step) * 0.025
            let result = solver.updateFramed(anchor: [0, 0, z], target: [0, 1.53, z - 6],
                                             preferredEye: [0, 2.75, z + 4.7], aspect: 16/9, elapsed: 1/60)
            let current: SIMD3<Float>
            switch result.placement {
            case let .tracking(eye): current = eye
            case let .blocked(eye, visible):
                current = eye
                if !visible { unframed += 1 }
            default: return XCTFail("Unexpected placement at \\(step): \\(result.placement)")
            }
            let target = try XCTUnwrap(result.target)
            let forward = simd_normalize(target - current)
            let side = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(side, forward)
            var inside = true
            for x: Float in [-0.25, 0, 0.25] {
                for y: Float in [0, 0.9, 1.8] {
                    for dz: Float in [-0.15, 0, 0.15] {
                        let ray = SIMD3<Float>(x, y, z + dz) - current
                        let depth = simd_dot(forward, ray)
                        let fits = depth >= 0.08 && depth <= 140
                            && abs(simd_dot(up, ray)) <= depth * tan(Float.pi / 6)
                            && abs(simd_dot(side, ray)) <= depth * tan(Float.pi / 6) * 16 / 9
                        inside = inside && fits
                        let from = SIMD2(current.x, current.z), to = SIMD2(x, z + dz)
                        let distance = simd_distance(from, to)
                        XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: from, toward: to, blockers: [wall]), distance)
                    }
                }
            }
            switch result.placement {
            case .tracking, .blocked(_, true): XCTAssertTrue(inside, "step \(step)")
            case .blocked(_, false): XCTAssertFalse(inside, "step \(step)")
            default: break
            }
            XCTAssertFalse(wall.contains([current.x, current.z], margin: 0.15))
            let start = SIMD2(previous.x, previous.z), end = SIMD2(current.x, current.z)
            let distance = simd_distance(start, end)
            XCTAssertLessThanOrEqual(simd_distance(previous, current), 0.10001)
            if distance > 0 {
                XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: start, toward: end, blockers: [wall]), distance)
            }
            previous = current
        }
        XCTAssertGreaterThan(unframed, 0, "A sealed retreat must not claim full framing")
    }
}

extension CameraContinuityTests {
    func testStationaryCandidateMakesRoomOnlyWhenPlayerApproaches() throws {
        let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.25, 0, -0.15], upper: [0.25, 1.8, 0.15]))
        func make() throws -> CameraContinuity {
            var solver = try XCTUnwrap(CameraContinuity(proxy: proxy, walls: [], occluders: .empty, anticipation: 0, speed: 6))
            XCTAssertEqual(solver.seed(eye: [0, 1.5, -4.7], anchor: [0, 0, -1.8], target: [0, 1.53, 4.2], aspect: 16/9),
                           .tracking(eye: [0, 1.5, -4.7]))
            return solver
        }
        var approaching = try make()
        let toward = approaching.updateFramed(anchor: [0, 0, -1.825], target: [0, 1.53, 4.175],
                                                preferredEye: [0, 1.5, -4.7], aspect: 16/9, elapsed: 1/60)
        guard case let .tracking(moved) = toward.placement else { return XCTFail("Expected safe retreat") }
        XCTAssertLessThan(moved.z, -4.7)
        XCTAssertLessThanOrEqual(simd_distance(moved, [0, 1.5, -4.7]), 0.10001)
        var departing = try make()
        let away = departing.updateFramed(anchor: [0, 0, -1.775], target: [0, 1.53, 4.225],
                                           preferredEye: [0, 1.5, -4.7], aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(away.placement, .tracking(eye: [0, 1.5, -4.7]))
        approaching.reset()
        XCTAssertEqual(approaching.seed(eye: [0, 1.5, -4.7], anchor: [0, 0, -1.8], target: [0, 1.53, 4.2], aspect: 16/9),
                       .tracking(eye: [0, 1.5, -4.7]))
        let reset = approaching.updateFramed(anchor: [0, 0, -1.775], target: [0, 1.53, 4.225],
                                             preferredEye: [0, 1.5, -4.7], aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(reset.placement, away.placement)
        XCTAssertEqual(reset.target, away.target)
    }
}
