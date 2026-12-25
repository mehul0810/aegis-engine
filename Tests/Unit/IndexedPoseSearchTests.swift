import AegisCore
import simd
import XCTest

final class IndexedPoseSearchTests: XCTestCase {
    /// Integral times and displacements make the independent oracle exact.
    /// Root(t) = -t², so the one-second displacement is -(2t + 1).
    private func search(count: Int, moving: Bool = true, splitContacts: Bool = false,
                        constantPose: Bool = false) throws -> PoseSearch {
        let rest = try XCTUnwrap(Skeleton.Transform())
        let skeleton = try XCTUnwrap(Skeleton(id: 82, joints: [
            .init(id: 1, parentIndex: nil, restLocal: rest),
            .init(id: 2, parentIndex: 0, restLocal: rest),
            .init(id: 3, parentIndex: 0, restLocal: rest)
        ], maximumJoints: 3))
        var root = [SkeletalClip.Keyframe](), foot = [SkeletalClip.Keyframe]()
        for t in 0...count {
            let origin = try XCTUnwrap(Skeleton.Transform(translation: [moving ? -Float(t * t) : 0, 0, 0]))
            let point = try XCTUnwrap(Skeleton.Transform(translation: constantPose ? .zero : Self.feature(t)))
            root.append(.init(timeSeconds: Double(t), transform: origin))
            foot.append(.init(timeSeconds: Double(t), transform: point))
        }
        let clip = try XCTUnwrap(SkeletalClip(skeleton: skeleton, durationSeconds: Double(count), tracks: [
            .init(jointIndex: 0, keyframes: root), .init(jointIndex: 1, keyframes: foot)
        ], maximumKeyframes: 2048))
        let samples = (0..<count).reversed().map { t in
            PoseSearch.Sample(clip: 0, timeSeconds: Double(t),
                              contact: splitContacts && t.isMultiple(of: 2) ? .right : .left)
        }
        return try PoseSearch(skeleton: skeleton, clips: [clip], samples: samples,
                              featureJoints: [2, 1], horizonSeconds: 1)
    }

    private static func feature(_ t: Int) -> SIMD3<Float> {
        [Float(t % 5), -1, Float((37 * t) % 101)]
    }

    func testMixedQueriesMatchExhaustiveAtFullBudgetWithInterruptedFades() throws {
        var search = try search(count: 512, splitContacts: true)
        for t in 0..<60 {
            let target = SIMD2<Float>(-Float((t * 97) % 1050), Float(t % 8))
            let weight = [0.0, 0.07, 0.375, 0.999, 1.0][t % 5]
            let current = SIMD3<Double>(search.player.pose.locals[1].translation)
            var best = Double.infinity, expected = -1
            let parity = t % 2
            for k in stride(from: parity, to: 512, by: 2) {
                let pose = simd_length_squared(current - SIMD3<Double>(Self.feature(k))) / 2
                let delta = SIMD2<Double>(-Double(2 * k + 1), 0) - SIMD2<Double>(target)
                let score = (1 - weight) * pose + weight * simd_length_squared(delta)
                if score < best { best = score; expected = k }
            }
            let hit = try search.selectMeasured(displacementXZ: target, contact: parity == 0 ? .right : .left,
                                                trajectoryWeight: weight, fadeSeconds: 0.4)
            XCTAssertEqual(hit.sample.timeSeconds, Double(expected))
            XCTAssertEqual(hit.examined + hit.pruned, 256)
            XCTAssertTrue(search.advance(seconds: 0.125))
        }
    }

    func testPurePoseAndTrajectoryBoundsActuallySkipCandidates() throws {
        var trajectory = try search(count: 512)
        let match = try trajectory.selectMeasured(displacementXZ: [-999, 0], contact: .left,
                                                   trajectoryWeight: 1, fadeSeconds: 0)
        XCTAssertEqual(match.sample.timeSeconds, 499)
        XCTAssertEqual(match.examined, 8)
        XCTAssertEqual(match.pruned, 504)
        var pose = try search(count: 512, moving: false)
        let closest = try pose.selectMeasured(displacementXZ: .zero, contact: .left,
                                              trajectoryWeight: 0, fadeSeconds: 0)
        XCTAssertEqual(closest.sample.timeSeconds, 0)
        XCTAssertGreaterThan(closest.pruned, 0)
        XCTAssertEqual(closest.examined + closest.pruned, 512)
        XCTAssertThrowsError(try search(count: 513))
    }

    func testEqualBoundInSecondHalfCanWinAndFlatDataFallsBack() throws {
        var indexed = try search(count: 16, constantPose: true)
        // The near half contains t=8. The equally good earlier t=7 must win.
        let match = try indexed.selectMeasured(displacementXZ: [-16, 0], contact: .left,
                                                trajectoryWeight: 1, fadeSeconds: 0)
        XCTAssertEqual(match.sample.timeSeconds, 7)
        XCTAssertEqual(match.examined, 16)
        let before = indexed.player.pose.locals
        XCTAssertThrowsError(try indexed.selectMeasured(displacementXZ: .zero, contact: .both,
                                                        trajectoryWeight: 1, fadeSeconds: 0)) {
            XCTAssertEqual($0 as? PoseSearch.Failure, .noCompatibleContact)
        }
        XCTAssertEqual(indexed.player.pose.locals, before)
        var flat = try search(count: 20, moving: false, constantPose: true)
        let fallback = try flat.selectMeasured(displacementXZ: .zero, contact: .left,
                                               trajectoryWeight: 0.5, fadeSeconds: 0)
        XCTAssertEqual(fallback.sample.timeSeconds, 0)
        XCTAssertEqual(fallback.examined, 20)
        XCTAssertEqual(fallback.pruned, 0)
    }
}
