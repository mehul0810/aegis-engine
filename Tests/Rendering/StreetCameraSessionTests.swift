import AegisCore
@testable import AegisMetal
@testable import AegisPlatform
import Metal
import simd
import XCTest

final class StreetCameraSessionTests: XCTestCase {
    private let layout = StreetLayout(footprint: Bounds([-30, -30], [30, 30]), buildings: [],
                                      playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])

    private func options(_ proxy: CameraVisibilityProxy? = nil) -> StreetCameraContinuityOptions {
        StreetCameraContinuityOptions(proxy: proxy ?? CameraVisibilityProxy(lower: [-0.275, 0, -0.17],
                                                                              upper: [0.275, 1.815, 0.17])!,
                                      anticipation: 6.5, speed: 6)
    }

    private func scene(_ z: Float, driving: Bool = false) -> SceneSnapshot {
        var result = StreetSimulation(layout: layout).snapshot
        result.player = Pose(position: [0, z], heading: .pi)
        result.driving = driving
        return result
    }

    func testNativeHostCameraDiagnosticPreservesHeldFramePixels() async throws {
        try await MainActor.run {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
            let layout = StreetLayout(footprint: Bounds([-30, -30], [30, 30]),
                                      buildings: [Bounds([-2, -1], [-0.65, 1]), Bounds([0.65, -1], [2, 1])],
                                      playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
            let proxy = try XCTUnwrap(CameraVisibilityProxy(lower: [-0.275, 0, -0.17], upper: [0.275, 1.815, 0.17]))
            @MainActor func makeRenderer(diagnosticsEnabled: Bool) throws -> StreetRenderer {
                let options = StreetCameraContinuityOptions(proxy: proxy, anticipation: 6.5, speed: 6,
                                                             diagnosticsEnabled: diagnosticsEnabled)
                return try Application(layout: layout, title: "Test", presentation: nil,
                                       decoration: nil, pointLight: nil, cameraContinuity: options).makeRenderer(device: device)
            }
            let traced = try makeRenderer(diagnosticsEnabled: true)
            let control = try makeRenderer(diagnosticsEnabled: false)
            var scene = StreetSimulation(layout: layout).snapshot
            scene.player = Pose(position: [0, 7], heading: .pi)
            let first = try readStreetPixels(traced, device: device, scene: scene, elapsed: 0)
            XCTAssertEqual(first, try readStreetPixels(control, device: device, scene: scene, elapsed: 0))
            scene.player = Pose(position: [0, 6.8], heading: .pi)
            let held = try readStreetPixels(traced, device: device, scene: scene, elapsed: 0)
            XCTAssertEqual(held, try readStreetPixels(control, device: device, scene: scene, elapsed: 0))
            XCTAssertEqual(traced.cameraStatus, .blocked(proxySamplesVisible: true))
            XCTAssertEqual(control.cameraStatus, traced.cameraStatus)
            let diagnostic = try XCTUnwrap(traced.cameraDiagnostic)
            XCTAssertFalse(diagnostic.rejections.isEmpty)
            XCTAssertEqual(diagnostic.hold?.proxySamplesVisible, true)
            XCTAssertNil(control.cameraDiagnostic)
            traced.resetCamera()
            XCTAssertNil(traced.cameraDiagnostic)
        }
    }

    func testIndependentSessionsAndLegacyControl() throws {
        var a = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options()))
        var b = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options()))
        var control = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: nil))
        let start = scene(7)
        let first = a.resolve(scene: start, aspect: 16/9, elapsed: 0)
        XCTAssertEqual(first.status, .tracking)
        XCTAssertEqual(first.eye, control.resolve(scene: start, aspect: 16/9, elapsed: nil).eye)
        XCTAssertEqual(b.resolve(scene: start, aspect: 16/9, elapsed: 0).eye, first.eye)
        let moved = scene(6.8)
        // A discarded render attempt cannot change the committed session.
        var discarded = a
        _ = discarded.resolve(scene: moved, aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(a.resolve(scene: start, aspect: 16/9, elapsed: 0).eye, first.eye)
        let aNext = a.resolve(scene: moved, aspect: 16/9, elapsed: 1/60)
        let bNext = b.resolve(scene: start, aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(bNext.eye, first.eye)
        XCTAssertLessThanOrEqual(simd_distance(try XCTUnwrap(aNext.eye), try XCTUnwrap(first.eye)), 0.10001)
        XCTAssertEqual(control.resolve(scene: moved, aspect: 16/9, elapsed: nil).status, .legacy)
        a.reset()
        XCTAssertEqual(a.resolve(scene: moved, aspect: 16/9, elapsed: 0).eye,
                       control.resolve(scene: moved, aspect: 16/9, elapsed: nil).eye)
        XCTAssertEqual(b.resolve(scene: start, aspect: 16/9, elapsed: 1/60).eye, first.eye)
    }

    func testRejectedSeedIsObservableAndCannotBecomeUncheckedJump() throws {
        let distant = try XCTUnwrap(CameraVisibilityProxy(lower: [10, 0, 0], upper: [11, 1, 1]))
        var session = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options(distant)))
        let first = session.resolve(scene: scene(7), aspect: 16/9, elapsed: 0)
        XCTAssertEqual(first.status, .noInitialView)
        XCTAssertNil(first.eye)
        let later = session.resolve(scene: scene(6), aspect: 16/9, elapsed: 1/60)
        XCTAssertEqual(later.status, .noInitialView)
        XCTAssertNil(later.eye)
        session.reset()
        XCTAssertEqual(session.resolve(scene: scene(7), aspect: 16/9, elapsed: 0).status, .noInitialView)
    }

    func testModeChangesResetAndDrivingMatchesLegacy() throws {
        var session = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options()))
        var control = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: nil))
        XCTAssertEqual(session.resolve(scene: scene(7), aspect: 16/9, elapsed: 0).status, .tracking)
        let driving = scene(7, driving: true)
        let result = session.resolve(scene: driving, aspect: 16/9, elapsed: nil)
        XCTAssertEqual(result.status, .driving)
        XCTAssertEqual(result.eye, control.resolve(scene: driving, aspect: 16/9, elapsed: nil).eye)
        let walking = scene(3)
        XCTAssertEqual(session.resolve(scene: walking, aspect: 16/9, elapsed: 0).eye,
                       control.resolve(scene: walking, aspect: 16/9, elapsed: nil).eye)
    }

    func testElapsedRequiredInvalidInputAndSkippedSubmissionClock() throws {
        var session = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options()))
        XCTAssertEqual(session.resolve(scene: scene(7), aspect: 16/9, elapsed: nil).status, .elapsedRequired)
        XCTAssertEqual(session.resolve(scene: scene(7), aspect: 16/9, elapsed: .nan).status, .invalidInput)
        let first = session.resolve(scene: scene(7), aspect: 16/9, elapsed: 0)
        var clock = CameraSubmissionClock()
        XCTAssertEqual(clock.elapsed(at: 10), 0)
        clock.commit(at: 10)
        XCTAssertEqual(clock.elapsed(at: 10.01), 0.01, accuracy: 0.00001)
        XCTAssertEqual(clock.elapsed(at: 10.05), 0.05, accuracy: 0.00001)
        let next = session.resolve(scene: scene(6.5), aspect: 16/9, elapsed: clock.elapsed(at: 10.05))
        XCTAssertLessThanOrEqual(simd_distance(try XCTUnwrap(first.eye), try XCTUnwrap(next.eye)), 0.20001)
        clock.commit(at: 10.05)
        XCTAssertEqual(clock.elapsed(at: 10.06), 0.01, accuracy: 0.00001)
        clock.reset()
        XCTAssertEqual(clock.elapsed(at: 20), 0)
    }

    func testDoorwaySweepAndBlockedStatus() throws {
        let fixture = StreetLayout(footprint: layout.footprint,
                                   buildings: [Bounds([-2, -1], [-0.65, 1]), Bounds([0.65, -1], [2, 1])],
                                   playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2.1, -0.5], upper: [1, 3, 0]))
        let occluders = try XCTUnwrap(CameraOccluders([plate]))
        var session = try XCTUnwrap(StreetCameraSession(layout: fixture, occluders: occluders, options: options()))
        var previous: SIMD3<Float>?
        for step in Array(0...400) + Array((0..<400).reversed()) {
            let resolved = session.resolve(scene: scene(7 - Float(step) * 0.02), aspect: 16/9, elapsed: 1/60)
            guard resolved.status == .tracking, let eye = resolved.eye else {
                return XCTFail("Step \(step) failed: \(resolved.status)")
            }
            if let previous {
                XCTAssertLessThanOrEqual(simd_distance(previous, eye), 0.10001)
                XCTAssertTrue(min(previous.z, eye.z) > 0.15 || max(previous.z, eye.z) < -0.65
                              || max(previous.y, eye.y) < 1.95)
            }
            // The camera remains between the padded doorway walls and the full proxy
            // corners remain inside the current frustum on this fixture.
            XCTAssertLessThan(abs(eye.x), 0.50)
            let target = resolved.target
            let forward = simd_normalize(target - eye)
            let side = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(side, forward)
            let z = 7 - Float(step) * 0.02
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
        var held = try XCTUnwrap(StreetCameraSession(layout: layout, occluders: .empty, options: options()))
        let initial = held.resolve(scene: scene(7), aspect: 16/9, elapsed: 0)
        let blocked = held.resolve(scene: scene(6.8), aspect: 16/9, elapsed: 0)
        XCTAssertEqual(blocked.status, .blocked(proxySamplesVisible: true))
        XCTAssertEqual(blocked.eye, initial.eye)
    }

    func testStandingTurnKeepsProxyFramedWithoutEyeOrAimJumps() throws {
        let fixture = StreetLayout(footprint: layout.footprint,
                                   buildings: [Bounds([-2, -1], [-0.65, 1]), Bounds([0.65, -1], [2, 1])],
                                   playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2.1, -0.5], upper: [1, 3, 0]))
        var session = try XCTUnwrap(StreetCameraSession(layout: fixture, occluders: try XCTUnwrap(CameraOccluders([plate])), options: options()))
        var previousEye: SIMD3<Float>?
        var previousForward: SIMD3<Float>?
        func check(_ frame: (eye: SIMD3<Float>?, target: SIMD3<Float>, status: StreetCameraStatus),
                   anchorZ: Float, step: Int) throws {
            let eye = try XCTUnwrap(frame.eye)
            let forward = simd_normalize(frame.target - eye)
            if let previousEye, let previousForward {
                XCTAssertLessThanOrEqual(simd_distance(previousEye, eye), 0.10001, "step \(step)")
                let from = SIMD2(previousEye.x, previousEye.z)
                let to = SIMD2(eye.x, eye.z)
                let distance = simd_distance(from, to)
                if distance > 0 {
                    XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: from, toward: to,
                                                                           blockers: fixture.pedestrianObstacles), distance)
                }
                let angle = atan2(simd_length(simd_cross(previousForward, forward)), simd_dot(previousForward, forward))
                XCTAssertLessThanOrEqual(angle, CameraContinuity.maximumAimSpeed / 60 + 0.0001, "step \(step)")
                XCTAssertTrue(min(previousEye.z, eye.z) > 0.15 || max(previousEye.z, eye.z) < -0.65
                              || max(previousEye.y, eye.y) < 1.95)
            }
            XCTAssertFalse(fixture.pedestrianObstacles.contains { $0.contains([eye.x, eye.z], margin: 0.15) })
            let side = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
            let up = simd_cross(side, forward)
            for x: Float in [-0.275, 0.275] {
                for y: Float in [0, 1.815] {
                    for dz: Float in [-0.17, 0.17] {
                        let ray = SIMD3<Float>(x, y, anchorZ + dz) - eye
                        let depth = simd_dot(forward, ray)
                        let eyePlan = SIMD2(eye.x, eye.z)
                        let pointPlan = SIMD2(x, anchorZ + dz)
                        let wallDistance = simd_distance(eyePlan, pointPlan)
                        XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: eyePlan, toward: pointPlan,
                                                                               blockers: fixture.pedestrianObstacles), wallDistance)
                        XCTAssertGreaterThanOrEqual(depth, 0.08)
                        XCTAssertLessThanOrEqual(abs(simd_dot(up, ray)), depth * tan(Float.pi / 6))
                        XCTAssertLessThanOrEqual(abs(simd_dot(side, ray)), depth * tan(Float.pi / 6) * 16 / 9)
                        // The eye-to-proxy ray is clear of the overhead plate in this fixture.
                        XCTAssertTrue(max(eye.y, y) < 2.1 || min(eye.z, anchorZ + dz) > 0
                                      || max(eye.z, anchorZ + dz) < -0.5)
                    }
                }
            }
            previousEye = eye
            previousForward = forward
        }
        for step in 0...250 {
            let z = 7 - Float(step) * 0.02
            let frame = session.resolve(scene: scene(z), aspect: 16/9, elapsed: 1/60)
            XCTAssertEqual(frame.status, .tracking)
            try check(frame, anchorZ: z, step: step)
        }
        var hidden = 0
        var firstHidden: Int?
        for step in 0...360 {
            var pivot = scene(2)
            pivot.player.heading = .pi + Float(step) * .pi / 180
            let frame = session.resolve(scene: pivot, aspect: 16/9, elapsed: 1/60)
            if frame.status == .blocked(proxySamplesVisible: false) { hidden += 1; firstHidden = firstHidden ?? step }
            XCTAssertTrue(frame.status == .tracking || frame.status == .blocked(proxySamplesVisible: true), "step \(step): \(frame.status)")
            try check(frame, anchorZ: 2, step: 251 + step)
        }
        XCTAssertEqual(hidden, 0, "Unframed pivot steps: \(hidden), first: \(String(describing: firstHidden))")
    }

    func testTurnThenWalkPastHeldEyeKeepsFullProxyFramed() throws {
        let fixture = StreetLayout(footprint: layout.footprint,
                                   buildings: [Bounds([-2, -1], [-0.65, 1]), Bounds([0.65, -1], [2, 1])],
                                   playerStart: [0, 7], carStart: [0, 0], goal: [0, -20])
        let plate = try XCTUnwrap(CameraOccluders.Volume(lower: [-1, 2.1, -0.5], upper: [1, 3, 0]))
        for turnSign: Float in [-1, 1] {
            var session = try XCTUnwrap(StreetCameraSession(layout: fixture, occluders: try XCTUnwrap(CameraOccluders([plate])), options: options()))
            var previousEye: SIMD3<Float>?
            var previousForward: SIMD3<Float>?
            func check(_ frame: (eye: SIMD3<Float>?, target: SIMD3<Float>, status: StreetCameraStatus),
                       anchorZ: Float, step: Int) throws {
                XCTAssertTrue(frame.status == .tracking || frame.status == .blocked(proxySamplesVisible: true), "step \(step): \(frame.status)")
                let eye = try XCTUnwrap(frame.eye)
                let forward = simd_normalize(frame.target - eye)
                if let previousEye, let previousForward {
                    XCTAssertLessThanOrEqual(simd_distance(previousEye, eye), 0.10001, "step \(step)")
                    let from = SIMD2(previousEye.x, previousEye.z), to = SIMD2(eye.x, eye.z)
                    let distance = simd_distance(from, to)
                    if distance > 0 {
                        XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: from, toward: to,
                                                                               blockers: fixture.pedestrianObstacles), distance)
                    }
                    let angle = atan2(simd_length(simd_cross(previousForward, forward)), simd_dot(previousForward, forward))
                    XCTAssertLessThanOrEqual(angle, CameraContinuity.maximumAimSpeed / 60 + 0.0001, "step \(step)")
                    XCTAssertTrue(min(previousEye.z, eye.z) > 0.15 || max(previousEye.z, eye.z) < -0.65
                                  || max(previousEye.y, eye.y) < 1.95)
                }
                XCTAssertFalse(fixture.pedestrianObstacles.contains { $0.contains([eye.x, eye.z], margin: 0.15) })
                let side = simd_normalize(simd_cross(forward, SIMD3<Float>(0, 1, 0)))
                let up = simd_cross(side, forward)
                for x: Float in [-0.275, 0, 0.275] {
                    for y: Float in [0, 0.9075, 1.815] {
                        for dz: Float in [-0.17, 0, 0.17] {
                            let ray = SIMD3<Float>(x, y, anchorZ + dz) - eye
                            let depth = simd_dot(forward, ray)
                            XCTAssertGreaterThanOrEqual(depth, 0.08)
                            XCTAssertLessThanOrEqual(abs(simd_dot(up, ray)), depth * tan(Float.pi / 6))
                            XCTAssertLessThanOrEqual(abs(simd_dot(side, ray)), depth * tan(Float.pi / 6) * 16 / 9)
                            XCTAssertTrue(max(eye.y, y) < 2.1 || min(eye.z, anchorZ + dz) > 0
                                          || max(eye.z, anchorZ + dz) < -0.5)
                            let eyePlan = SIMD2(eye.x, eye.z), pointPlan = SIMD2(x, anchorZ + dz)
                            let distance = simd_distance(eyePlan, pointPlan)
                            XCTAssertGreaterThanOrEqual(FollowCamera.clearDistance(from: eyePlan, toward: pointPlan,
                                                                                   blockers: fixture.pedestrianObstacles), distance)
                        }
                    }
                }
                previousEye = eye
                previousForward = forward
            }
            for step in 0...250 {
                let z = 7 - Float(step) * 0.02
                try check(session.resolve(scene: scene(z), aspect: 16/9, elapsed: 1/60), anchorZ: z, step: step)
            }
            for step in 0...180 {
                var pivot = scene(2)
                pivot.player.heading = .pi + turnSign * Float(step) * .pi / 180
                try check(session.resolve(scene: pivot, aspect: 16/9, elapsed: 1/60), anchorZ: 2, step: 251 + step)
            }
            let heldEye = try XCTUnwrap(previousEye)
            var earlyEye: SIMD3<Float>?
            for step in 0...240 {
                let z = 2 - Float(step) * 0.025
                var walk = scene(z)
                walk.player.heading = 0
                let frame = session.resolve(scene: walk, aspect: 16/9, elapsed: 1/60)
                try check(frame, anchorZ: z, step: 432 + step)
                if step == 50 { earlyEye = frame.eye }
            }
            // The player passes the old held-eye position, and the eye moved before the
            // first unframed step (69) observed in the original regression.
            XCTAssertLessThan(-4, heldEye.z)
            XCTAssertGreaterThan(simd_distance(try XCTUnwrap(earlyEye), heldEye), 0.1)
        }
    }

    func testInvalidConfigurationRejected() {
        XCTAssertNil(StreetCameraSession(layout: layout, occluders: .empty,
                                         options: StreetCameraContinuityOptions(proxy: options().proxy,
                                                                                anticipation: .nan, speed: 6)))
    }
}
