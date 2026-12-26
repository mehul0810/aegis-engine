import AegisCore
import simd
import XCTest

final class CharacterMotorTests: XCTestCase {
    func testClearanceBeforeStepAndAfterDescent() throws {
        let window = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 12, liftOff: 1, touchdown: 11))
        let start = SIMD3<Float>(0, 0, 0)
        let end = SIMD3<Float>(0, 0.15, 0.40)
        for t in 0...12 {
            let up = try XCTUnwrap(window.footTarget(at: Double(t), from: start, to: end, clearanceMetres: 0.07))
            let down = try XCTUnwrap(window.footTarget(at: Double(12 - t), from: end, to: start, clearanceMetres: 0.07))
            XCTAssertLessThan(simd_distance(up, down), 1e-6)
            if t <= 1 { XCTAssertEqual(up, start) }
            if t >= 11 { XCTAssertEqual(up, end) }
            if t == 5 { XCTAssertEqual(up.y, 0.22, accuracy: 1e-6) }
            if up.z >= 0.10 { XCTAssertGreaterThanOrEqual(up.y, end.y) }
        }
        XCTAssertNil(window.footTarget(at: .nan, from: start, to: end, clearanceMetres: 0.01))
        XCTAssertNil(window.footTarget(at: 0, from: start, to: end, clearanceMetres: -1))
        XCTAssertNil(window.footTarget(at: 0, from: start, to: [.nan, 0, 0], clearanceMetres: 0))
    }

    func testStepTimingPreservesLegacyAndLevelGround() throws {
        let swing = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 20, liftOff: 3, touchdown: 18))
        let legacy = try XCTUnwrap(SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.4, travelDelay: 0.2))
        let later = try XCTUnwrap(SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.6, travelDelay: 0.3))
        let a = SIMD3<Float>(-0.1, 0.1, 0.4)
        for y: Float in [0, 0.1, 0.2] {
            let b = SIMD3<Float>(0.1, y, 0.9)
            for i in -4...84 {
                let tick = Double(i) * 0.25
                let original = try XCTUnwrap(swing.footTarget(at: tick, from: a, to: b, clearanceMetres: 0.06))
                XCTAssertEqual(swing.footTarget(at: tick, from: a, to: b, clearanceMetres: 0.06,
                                                timing: legacy), original)
                if y == a.y {
                    XCTAssertEqual(swing.footTarget(at: tick, from: a, to: b, clearanceMetres: 0.06,
                                                    timing: later), original)
                }
            }
        }
    }

    func testStepTimingClearsEdgeWithoutMovingEitherContact() throws {
        let window = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 1.5, liftOff: 0.25, touchdown: 1.25))
        let timing = try XCTUnwrap(SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.6, travelDelay: 0.3))
        let from = SIMD3<Float>.zero, to = SIMD3<Float>(0, 0.12, 0.52)
        func foot(_ t: Double, down: Bool = false) throws -> SIMD3<Float> {
            try XCTUnwrap(window.footTarget(at: 0.25 + t, from: down ? to : from, to: down ? from : to,
                                            clearanceMetres: 0.06, timing: timing))
        }
        XCTAssertEqual(try foot(-1), from)
        XCTAssertEqual(try foot(1.5), to)
        XCTAssertEqual(try foot(0.3).z, 0, accuracy: 1e-7)
        XCTAssertEqual(try foot(0.6).y, 0.18, accuracy: 1e-6)
        XCTAssertEqual(try foot(0.65).z, 0.26, accuracy: 1e-6)
        for i in 0...1000 {
            let t = Double(i) / 1000
            let up = try foot(t)
            XCTAssertLessThan(simd_distance(up, try foot(1 - t, down: true)), 1e-6)
            if up.z >= 0.045 { XCTAssertGreaterThanOrEqual(up.y, to.y) }
        }
        for (t, axis) in [(0.0, 1), (0.3, 2), (0.6, 1), (1.0, 1), (1.0, 2)] {
            let p = try foot(t)[axis]
            for h in [-0.0001, 0.0001] {
                XCTAssertEqual(try foot(t + h)[axis], p, accuracy: 1e-7)
            }
        }
    }

    func testLaterApexPreservesForwardPathOnAnElevenTickStep() throws {
        let window = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 96, liftOff: 41, touchdown: 52))
        let timing = try XCTUnwrap(SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.55, travelDelay: 0.2))
        let a = SIMD3<Float>(0, 0, 0.72), b = SIMD3<Float>(0, 0.12, 1.66)
        for tick in 41...52 {
            let t = Double(tick)
            let old = try XCTUnwrap(window.footTarget(at: t, from: a, to: b, clearanceMetres: 0.1))
            let up = try XCTUnwrap(window.footTarget(at: t, from: a, to: b, clearanceMetres: 0.1, timing: timing))
            let down = try XCTUnwrap(window.footTarget(at: 93 - t, from: b, to: a,
                                                       clearanceMetres: 0.1, timing: timing))
            XCTAssertEqual(old.z, up.z)
            XCTAssertLessThan(simd_distance(up, down), 1e-6)
            if tick == 45 {
                XCTAssertEqual(up.z, 0.821897, accuracy: 1e-6)
                XCTAssertEqual(old.y, 0.214876, accuracy: 1e-6)
                XCTAssertEqual(up.y, 0.161340, accuracy: 1e-6)
            }
            if tick == 47 {
                XCTAssertEqual(old.y, 0.205219, accuracy: 1e-6)
                XCTAssertEqual(up.y, 0.219955, accuracy: 1e-6)
            }
        }
    }

    func testToeLiftAndDipHaveLevelStationaryHandoffs() throws {
        let timing = try XCTUnwrap(SkeletalBody.SwingWindow.StepTiming(ascentApexPhase: 0.6, travelDelay: 0.2))
        func angle(_ phase: Double) throws -> Float {
            try XCTUnwrap(timing.footPitch(atPhase: phase, toeLiftRadians: 0.12, toeDipRadians: 0.04))
        }
        XCTAssertEqual(try angle(0.45), -0.12, accuracy: 1e-7)
        XCTAssertEqual(try angle(0.8), 0.04, accuracy: 1e-7)
        for t: Double in [0, 0.1, 0.3, 0.6, 1] {
            XCTAssertEqual(try angle(t), 0)
            for h in [-0.00001, 0.00001] where (0...1).contains(t + h) {
                XCTAssertLessThan(abs(try angle(t + h)), 1e-8)
            }
        }
        for bad in [Float.nan, -.infinity, .infinity, -0.001, (Float.pi / 6).nextUp] {
            XCTAssertNil(timing.footPitch(atPhase: 0, toeLiftRadians: bad, toeDipRadians: 0))
            XCTAssertNil(timing.footPitch(atPhase: 1, toeLiftRadians: 0, toeDipRadians: bad))
        }
        for bad in [Double.nan, -.infinity, .infinity, -0.01, 1.0.nextUp] {
            XCTAssertNil(timing.footPitch(atPhase: bad, toeLiftRadians: 0.1, toeDipRadians: 0.04))
        }
        XCTAssertEqual(timing.footPitch(atPhase: 0.8, toeLiftRadians: .pi / 6, toeDipRadians: 0), 0)
        XCTAssertEqual(try angle(0.8), 0.04, accuracy: 1e-7)
    }

    func testInvalidStepTimingAndTargetDoNotAffectNextSample() throws {
        typealias Timing = SkeletalBody.SwingWindow.StepTiming
        for peak in [Double.nan, .infinity, -.infinity, 0.25.nextDown, 0.75.nextUp] {
            XCTAssertNil(Timing(ascentApexPhase: peak, travelDelay: 0))
        }
        for delay in [Double.nan, .infinity, -.infinity, -0.01, 0.3, 0.31] {
            XCTAssertNil(Timing(ascentApexPhase: 0.3, travelDelay: delay))
        }
        XCTAssertNil(Timing(ascentApexPhase: 0.75, travelDelay: 0.4.nextUp))
        XCTAssertNotNil(Timing(ascentApexPhase: 0.25, travelDelay: 0))
        let latest = try XCTUnwrap(Timing(ascentApexPhase: 0.75, travelDelay: 0.4))
        let w = try XCTUnwrap(SkeletalBody.SwingWindow(duration: 1, liftOff: 0, touchdown: 1))
        let end = SIMD3<Float>(0, 0.10, 0.4)
        XCTAssertNil(w.footTarget(at: .nan, from: .zero, to: end, clearanceMetres: 0.05, timing: latest))
        XCTAssertNil(w.footTarget(at: 1, from: .zero, to: end, clearanceMetres: -1, timing: latest))
        XCTAssertNil(w.footTarget(at: 0, from: .zero, to: [0, .infinity, 0], clearanceMetres: 0, timing: latest))
        XCTAssertNil(w.footTarget(at: 1, from: .zero, to: [0, .greatestFiniteMagnitude, 0],
                                  clearanceMetres: .greatestFiniteMagnitude, timing: latest))
        XCTAssertEqual(w.footTarget(at: 1, from: .zero, to: end, clearanceMetres: 0.05, timing: latest), end)
    }

    func testPelvisDropPreservesLegReachAndRejectsInvalidTargets() throws {
        let hip = try XCTUnwrap(Skeleton.Transform(translation: [0, 1, 0]))
        let bone = try XCTUnwrap(Skeleton.Transform(translation: [0, -0.5, 0]))
        let rig = try XCTUnwrap(Skeleton(id: 1, joints: [
            .init(id: 1, parentIndex: nil, restLocal: hip),
            .init(id: 2, parentIndex: 0, restLocal: bone),
            .init(id: 3, parentIndex: 1, restLocal: bone)
        ], maximumJoints: 3))
        func drop(_ target: SIMD3<Float>, reserve: Float = 0) -> Float? {
            rig.requiredDrop(for: rig.restPose, tip: 2, target: target, reserve: reserve)
        }
        XCTAssertEqual(try XCTUnwrap(drop([0, 0, 0.6])), 0.2, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(drop(.zero, reserve: 0.03)), 0.03, accuracy: 1e-6)
        XCTAssertEqual(drop([0, 0.2, 0]), 0)
        XCTAssertNil(drop([0, 1.1, 0]))
        XCTAssertNil(drop([1.1, 0, 0]))
        XCTAssertNil(drop([0, .infinity, 0]))
        XCTAssertNil(drop(.zero, reserve: -1))
        XCTAssertNil(drop(.zero, reserve: 1))
    }
}
