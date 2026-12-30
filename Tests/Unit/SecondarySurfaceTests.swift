@testable import AegisCore
import simd
import XCTest

final class SecondarySurfaceTests: XCTestCase {
    private func binding() throws -> SkinBinding {
        let rig = try XCTUnwrap(Skeleton(id: 8, joints: [
            .init(id: 1, parentIndex: nil, restLocal: XCTUnwrap(Skeleton.Transform()))
        ], maximumJoints: 1))
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: [0,0,0], normal: [0,0,1]),
            .init(position: [0,-1,0], normal: [0,0,1]),
            .init(position: [1,-1,0], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: [0.4,0.4,0.4]))
        let weight = try XCTUnwrap(SkinBinding.Influences(jointIndices: .zero, weights: [1,0,0,0]))
        return try XCTUnwrap(SkinBinding(skeleton: rig, mesh: mesh,
            influences: Array(repeating: weight, count: 3)))
    }

    private let particles: [SecondarySurface.Particle] = [
        .init(vertex: 0, pinned: true), .init(vertex: 1, pinned: false), .init(vertex: 2, pinned: false)
    ]

    private func config(stretch: Double = 0.1, penetration: Double = 0.01) throws -> SecondarySurface.Configuration {
        try XCTUnwrap(.init(substeps: 2, fullIterations: 8, reducedIterations: 4, damping: 0.98,
                           maximumSpeed: 20, maximumLocalMetres: 20,
                           stretchToleranceMetres: stretch, penetrationToleranceMetres: penetration))
    }

    private func surface(stretch: Double = 0.1) throws -> SecondarySurface {
        try .init(binding: binding(), particles: particles, edges: [.init(0,1),.init(1,2)],
                  configuration: config(stretch: stretch))
    }

    func testParticleLoadsValidateBeforeMutationAndMatchUniformPath() throws {
        var a = try surface(), b = a
        let pose = a.binding.skeleton.restPose
        let force = SIMD3<Float>(0,0,5)
        for invalid: [SIMD3<Float>] in [[], [force,force], [force,force,[0,0,.nan]],
                                        [[1001,0,0],force,force]] {
            XCTAssertThrowsError(try a.advance(pose: pose, seconds: 1/60, accelerations: invalid,
                                               proxies: [], detail: .full))
        }
        try a.advance(pose: pose, seconds: 1/60, accelerations: [.zero,force,force], proxies: [], detail: .full)
        try b.advance(pose: pose, seconds: 1/60, acceleration: force, proxies: [], detail: .full)
        XCTAssertEqual(a.posedPositions, b.posedPositions)
        try a.advance(pose: pose, seconds: 1/60, accelerations: [.zero,force,-force], proxies: [], detail: .full)
        XCTAssertGreaterThan(a.posedPositions[1].z, a.posedPositions[2].z)
    }

    func testPinnedGuideAndDetailChangesKeepAdvancingState() throws {
        var guide = try surface()
        let rig = guide.binding.skeleton
        for index in 1...20 {
            let shift = Float(index) / 100
            let pose = try XCTUnwrap(rig.pose(localTransforms: [
                XCTUnwrap(Skeleton.Transform(translation: [shift,0,0]))
            ]))
            let previous = guide.posedPositions
            let report = try guide.advance(pose: pose, seconds: 1.0/60, acceleration: [0,-9.81,2],
                proxies: [], detail: index < 10 ? .full : .reduced)
            XCTAssertEqual(report.outcome, .simulated)
            XCTAssertEqual(report.constraintVisits, index < 10 ? 32 : 16)
            XCTAssertEqual(guide.posedPositions[0].x, shift, accuracy: 1e-6)
            XCTAssertNotEqual(guide.posedPositions[1], previous[1])
        }
        let teleported = try XCTUnwrap(rig.pose(localTransforms: [
            XCTUnwrap(Skeleton.Transform(translation: [5,1,0]))
        ]))
        let reset = try guide.advance(pose: teleported, seconds: 1.0/60,
            acceleration: .zero, proxies: [], detail: .reduced, reset: true)
        XCTAssertEqual(reset.outcome, .skinnedReset)
        XCTAssertEqual(reset.peakPairOverlapMetres, 0)
        XCTAssertEqual(reset.peakProxyOverlapMetres, 0)
        XCTAssertEqual(guide.posedPositions, [[5,1,0],[5,0,0],[6,0,0]])
    }

    func testArticulatedContactAtIntermediateSubstepOnly() throws {
        typealias C = SecondarySurface.Capsule
        let moving = try XCTUnwrap(C(start: [-0.5,-1,0.2], end: [0.5,-1,0.2],
            previous: ([-0.5,-1,-0.2], [0.5,-1,-0.2]), radiusMetres: 0.02, particles: 1..<2))
        let still = try XCTUnwrap(C(start: moving.start, end: moving.end,
            radiusMetres: moving.radiusMetres, particles: 1..<2))
        let disjoint = try XCTUnwrap(C(start: moving.start, end: moving.end, previous: moving.previous,
            radiusMetres: moving.radiusMetres, particles: 2..<3))
        let reversed = try XCTUnwrap(C(start: moving.end, end: moving.start,
            previous: (moving.previous.end,moving.previous.start), radiusMetres: moving.radiusMetres, particles: 1..<2))
        for detail in [SecondarySurface.Detail.full, .reduced] {
            var guide = try surface()
            let report = try guide.advance(pose: guide.binding.skeleton.restPose, seconds: 1.0/60,
                accelerations: [.zero,.zero,.zero], proxies: [], capsules: [still,moving,disjoint], detail: detail)
            XCTAssertEqual(report.outcome, .simulated)
            XCTAssertEqual(report.peakCapsuleOverlapsMetres, [0,Double(moving.radiusMetres),0])
            XCTAssertEqual(report.collisionVisits, 3 * 2 * (detail == .full ? 8 : 4))
            XCTAssertLessThan(report.maximumPenetrationMetres, 1e-8)
            XCTAssertEqual(guide.posedPositions[0], .zero)
            XCTAssertGreaterThan(guide.posedPositions[1].z, 0.015)
            var swapped = try surface()
            try swapped.advance(pose: swapped.binding.skeleton.restPose, seconds: 1.0/60,
                accelerations: [.zero,.zero,.zero], proxies: [], capsules: [reversed], detail: detail)
            XCTAssertEqual(swapped.posedPositions, guide.posedPositions)
        }
    }

    func testSweptCapsuleCatchesBetweenSamplesInBothDirections() throws {
        typealias S = SecondarySurface
        for sign in [Float(1),-1] {
            for mode in [S.Detail.full, .reduced] {
                for span in [Float(0),0.25] {
                    // Both samples at -60 and +40 mm miss this 10 mm proxy.
                    let cap = try XCTUnwrap(S.Capsule(start: [-span,-1,0.04*sign], end: [span,-1,0.04*sign],
                        previous: ([-span,-1,-0.16*sign], [span,-1,-0.16*sign]), radiusMetres: 0.01, particles: 1..<2))
                    var discrete = try surface(), swept = discrete
                    let pose = swept.binding.skeleton.restPose
                    let loads = [SIMD3<Float>](repeating: .zero, count: 3)
                    let original = try discrete.advance(pose: pose, seconds: 1/60, accelerations: loads,
                        proxies: [], capsules: [cap], detail: mode)
                    XCTAssertEqual(original.maximumSweepCorrectionMetres, 0)
                    XCTAssertEqual(discrete.posedPositions[1].z, 0)
                    let hit = try swept.advance(pose: pose, seconds: 1/60, accelerations: loads,
                        proxies: [], capsules: [cap], sampling: .swept, detail: mode)
                    XCTAssertEqual(hit.outcome, .simulated)
                    XCTAssertEqual(hit.maximumSweepCorrectionMetres, 0.05, accuracy: 1e-6)
                    XCTAssertEqual(hit.collisionVisits, original.collisionVisits)
                    // The edge constraints can slide the contact along the cap.
                    let point = swept.posedPositions[1]
                    XCTAssertGreaterThan(point.z * sign, 0.04)
                    let closest = SIMD3<Float>(min(span,max(-span,point.x)),-1,0.04*sign)
                    XCTAssertGreaterThanOrEqual(simd_distance(point,closest), cap.radiusMetres - 1e-6)
                    XCTAssertEqual(swept.posedPositions[0], .zero)
                    let reset = try swept.advance(pose: pose, seconds: 1/60, accelerations: loads,
                        proxies: [], capsules: [cap], sampling: .swept, detail: mode, reset: true)
                    XCTAssertEqual(reset.maximumSweepCorrectionMetres, 0)
                    XCTAssertEqual(swept.posedPositions, discrete.posedPositions)
                }
            }
        }
    }

    func testRotatingSweepNearMissAndConflictingSweepRecovery() throws {
        typealias S = SecondarySurface
        var guide = try surface(stretch: 0.000001)
        let pose = guide.binding.skeleton.restPose, rest = guide.posedPositions
        func step(_ arms: [S.Capsule]) throws -> S.Report {
            return try guide.advance(pose: pose, seconds: 1/60, accelerations: [.zero,.zero,.zero],
                proxies: [], capsules: arms, sampling: .swept, detail: .reduced)
        }
        let clear = try XCTUnwrap(S.Capsule(start: [-0.1,-1.011,0.12], end: [0.1,-1.011,0.08],
            previous: ([-0.2,-1.011,-0.25], [0.2,-1.011,-0.35]), radiusMetres: 0.01, particles: 1..<2))
        XCTAssertEqual(try step([clear]).maximumSweepCorrectionMetres, 0)
        // A wide bar moves outward along the taut edge through the free point.
        let bar = try XCTUnwrap(S.Capsule(start: [-2,-1.1,0], end: [2,-1.1,0],
            previous: ([-2,-0.6,0],[2,-0.6,0]), radiusMetres: 0.01, particles: 1..<2))
        let blocked = try step([bar])
        XCTAssertGreaterThan(blocked.maximumSweepCorrectionMetres, 0.05)
        XCTAssertEqual(blocked.outcome, .skinnedFallback)
        XCTAssertEqual(guide.posedPositions, rest)
        XCTAssertEqual(try step([clear]).outcome, .simulated)
        XCTAssertEqual(guide.posedPositions, rest)
    }

    func testSweepDoesNotDragClearParticlesWithRotatingOrGrazingProxies() throws {
        typealias V = SIMD3<Float>
        let a = V(-0.25,-1,0.011), b = V(0.25,-1,0.011)
        let c = V(-0.25,-1,-0.049), d = V(0.25,-1,0.071)
        // These pass the AABB filter. The rotating line never gets closer
        // than .011 / sqrt(1 + (.06/.25)^2). The point clears by 1 µm.
        let p = V(-0.1880008,-1,-0.2339994), q = V(0.0519992,-1,0.0860006)
        for (x,y,z,w) in [(a,b,c,d),(b,a,d,c),(p,p,q,q)] {
            let arm = try XCTUnwrap(SecondarySurface.Capsule(start: z, end: w, previous: (x,y),
                radiusMetres: 0.01, particles: 1..<2))
            var guide = try surface()
            let rest = guide.posedPositions
            let report = try guide.advance(pose: guide.binding.skeleton.restPose, seconds: 1/60,
                accelerations: [.zero,.zero,.zero], proxies: [], capsules: [arm], sampling: .swept, detail: .full)
            XCTAssertEqual(report.outcome, .simulated)
            XCTAssertEqual(report.maximumSweepCorrectionMetres, 0)
            XCTAssertEqual(guide.posedPositions, rest)
        }
    }

    func testCoincidentSweepDoesNotNormalizeAxialRoundoff() throws {
        let point = SIMD3<Double>(0,-1,0)
        for (x,y) in [(Float(-0.05),Float(0.21)),(0.21,-0.05)] {
            let cap = try XCTUnwrap(SecondarySurface.Capsule(start: [x,-1,0.08], end: [y,-1,0.08],
                previous: ([x,-1,0],[y,-1,0]), radiusMetres: 0.01, particles: 1..<2))
            let segment = SecondarySurface.Segment(cap, alpha: 0.5, substeps: 2)
            XCTAssertEqual(segment.sweep(from: point, to: point), .zero)
        }
    }

    func testSlidingJacketContactClearsTheTangentPlane() throws {
        // Replay tick 349, substep three. A projection on the full axis
        // puts the far end one Double ulp behind the local contact plane.
        let band = try XCTUnwrap(SecondarySurface.Capsule(start: [-0.055,1.272,0.044],
            end: [0.055,1.272,0.044], radiusMetres: 0.1, particles: 1..<2))
        let segment = SecondarySurface.Segment(band, alpha: 0.75, substeps: 4)
        let p = SIMD3<Double>(0.010998032391341383,1.2709006829249931,0.1439939590722507)
        let q = SIMD3<Double>(0.010996560802407202,1.2709003765557088,0.14399395570378837)
        // Verify the closest point in the perpendicular plane independently.
        let a = SIMD2(p.y-segment.start.y,p.z-segment.start.z)
        let velocity = SIMD2(q.y-p.y,q.z-p.z)
        let t = -simd_dot(a,velocity)/simd_length_squared(velocity)
        XCTAssertTrue((0...1).contains(t))
        XCTAssertGreaterThan(simd_length(a+t*velocity), segment.radius)
        XCTAssertEqual(segment.sweep(from: p, to: q), .zero)
    }

    func testUnresolvedSweepFallsBackWithoutInventingContactAndRecovers() throws {
        // A fast rotating end defeats the line clearance bound and all
        // twelve advancement steps even though neither sample penetrates.
        let arm = try XCTUnwrap(SecondarySurface.Capsule(start: [-0.25,-1,-0.085], end: [0.25,-1,0.115],
            previous: ([-0.25,-1,0.0101],[0.25,-1,0.0101]), radiusMetres: 0.01, particles: 1..<2))
        var guide = try surface()
        let rest = guide.posedPositions
        let attempt = try guide.advance(pose: guide.binding.skeleton.restPose, seconds: 1/60,
            accelerations: [.zero,.zero,.zero], proxies: [], capsules: [arm], sampling: .swept, detail: .full)
        XCTAssertTrue(attempt.unresolvedSweep)
        XCTAssertEqual(attempt.outcome, .skinnedFallback)
        XCTAssertEqual(attempt.maximumSweepCorrectionMetres, 0)
        XCTAssertEqual(attempt.maximumPenetrationMetres, 0)
        XCTAssertEqual(guide.posedPositions, rest)
        let clear = try XCTUnwrap(SecondarySurface.Capsule(start: arm.start, end: arm.end,
            radiusMetres: arm.radiusMetres, particles: arm.particles))
        let retry = try guide.advance(pose: guide.binding.skeleton.restPose, seconds: 1/60,
            accelerations: [.zero,.zero,.zero], proxies: [], capsules: [clear], sampling: .swept, detail: .full)
        XCTAssertFalse(retry.unresolvedSweep)
        XCTAssertEqual(retry.outcome, .simulated)
        XCTAssertEqual(guide.posedPositions, rest)
    }

    func testSweptGarmentPairCannotExchangeSidesBetweenSamples() throws {
        let original = try binding()
        let mesh = try XCTUnwrap(SceneMesh(vertices: [
            .init(position: .zero, normal: [0,0,1]),
            .init(position: [-0.02,-1,0], normal: [0,0,1]),
            .init(position: [0.02,-1,0], normal: [0,0,1])
        ], indices: [0,1,2], linearColor: [0.4,0.4,0.4]))
        let skin = try XCTUnwrap(SkinBinding(skeleton: original.skeleton, mesh: mesh, influences: original.influences))
        let configuration = try XCTUnwrap(SecondarySurface.Configuration(substeps: 1, fullIterations: 8,
            reducedIterations: 4, damping: 1, maximumSpeed: 5, maximumLocalMetres: 2,
            stretchToleranceMetres: 0.000001, penetrationToleranceMetres: 0.000001))
        var patch = try SecondarySurface(binding: skin, particles: particles, edges: [.init(0,1),.init(0,2)],
            configuration: configuration, separations: [.init(1,2,minimumMetres: 0.01)])
        var discrete = patch
        let loads: [SIMD3<Float>] = [.zero,[144,0,0],[-144,0,0]]
        try discrete.advance(pose: skin.skeleton.restPose, seconds: 1/60, accelerations: loads,
                             proxies: [], detail: .full)
        XCTAssertGreaterThan(discrete.posedPositions[1].x, discrete.posedPositions[2].x)
        let report = try patch.advance(pose: skin.skeleton.restPose, seconds: 1/60, accelerations: loads,
                                       proxies: [], capsules: [], sampling: .swept, detail: .full)
        XCTAssertEqual(report.outcome, .simulated)
        XCTAssertEqual(report.peakPairOverlapMetres, 0)
        XCTAssertEqual(report.maximumSweepCorrectionMetres, 0.05, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(patch.posedPositions[2].x - patch.posedPositions[1].x, 0.009999)
    }

    func testCollapsedCapsuleUsesSymmetricIncomingMotion() throws {
        let a = SIMD3<Float>(0.2,-1,-0.5), b = SIMD3<Float>(0.2,-1,0.5)
        for detail in [SecondarySurface.Detail.full, .reduced] {
            var samples = [[SIMD3<Float>]]()
            for ends in [(a,b),(b,a)] {
                var patch = try surface()
                let cap = try XCTUnwrap(SecondarySurface.Capsule(start: [0,-1,0], end: [0,-1,0],
                    previous: ends, radiusMetres: 0.02, particles: 1..<2))
                let report = try patch.advance(pose: patch.binding.skeleton.restPose, seconds: 1.0/60,
                    accelerations: [.zero,.zero,.zero], proxies: [], capsules: [cap], detail: detail)
                XCTAssertEqual(report.outcome, .simulated)
                XCTAssertLessThan(patch.posedPositions[1].x, 0)
                XCTAssertEqual(patch.posedPositions[1].z, 0)
                samples.append(patch.posedPositions)
            }
            XCTAssertEqual(samples[0], samples[1])
        }
    }

    func testConflictingCapsulesRejectResidualAndResetPeaks() throws {
        var guide = try surface()
        let pose = guide.binding.skeleton.restPose
        let both = try [Float(-0.02),0.02].map { z in
            try XCTUnwrap(SecondarySurface.Capsule(start: [-0.5,-1,z], end: [0.5,-1,z],
                radiusMetres: 0.03, particles: 1..<2))
        }
        let report = try guide.advance(pose: pose, seconds: 1.0/60,
            accelerations: [.zero,.zero,.zero], proxies: [], capsules: both, detail: .full)
        XCTAssertEqual(report.outcome, .skinnedFallback)
        XCTAssertLessThan(report.maximumConstraintErrorMetres, 0.1)
        XCTAssertGreaterThan(report.maximumPenetrationMetres, 0.01)
        XCTAssertTrue(report.peakCapsuleOverlapsMetres.allSatisfy { $0 > 0 })
        let reset = try guide.advance(pose: pose, seconds: 1.0/60,
            accelerations: [.zero,.zero,.zero], proxies: [], capsules: both, detail: .full, reset: true)
        XCTAssertEqual(reset.peakCapsuleOverlapsMetres, [0,0])
        XCTAssertEqual(reset.collisionVisits, 0)
    }

    func testCapsuleEndCapAndCollapsedAxisMatchPointProxy() throws {
        let center = SIMD3<Float>(0,-1,0.01)
        let sphere = try XCTUnwrap(SecondarySurface.Sphere(center: center, radiusMetres: 0.03))
        var reference = try surface()
        let pose = reference.binding.skeleton.restPose
        let control = try reference.advance(pose: pose, seconds: 1.0/60,
            acceleration: .zero, proxies: [sphere], detail: .full)
        XCTAssertGreaterThan(control.peakProxyOverlapMetres, 0.019)
        for end in [center, center + [0,0,0.3]] {
            let cap = try XCTUnwrap(SecondarySurface.Capsule(start: center, end: end,
                radiusMetres: sphere.radiusMetres, particles: 0..<3))
            var patch = try surface()
            let report = try patch.advance(pose: pose, seconds: 1.0/60, accelerations: [.zero,.zero,.zero],
                proxies: [], capsules: [cap], detail: .full)
            XCTAssertEqual(report.outcome, .simulated)
            XCTAssertEqual(report.peakProxyOverlapMetres, control.peakProxyOverlapMetres)
            XCTAssertEqual(patch.posedPositions, reference.posedPositions)
        }
    }

    func testCapsuleBoundsRollbackAndRecovery() throws {
        typealias C = SecondarySurface.Capsule
        XCTAssertNil(C(start: .zero, end: .zero, radiusMetres: 1, particles: -1..<1))
        XCTAssertNil(C(start: .zero, end: .zero, radiusMetres: 1, particles: 0..<0))
        XCTAssertNil(C(start: .zero, end: .zero, previous: (.zero,[0,.nan,0]), radiusMetres: 1, particles: 0..<1))
        XCTAssertNil(C(start: .zero, end: .zero, radiusMetres: .infinity, particles: 0..<1))
        var guide = try surface()
        let pose = guide.binding.skeleton.restPose
        let off = try XCTUnwrap(C(start: [4,0,0], end: [5,0,0], radiusMetres: 1, particles: 0..<3))
        let sphere = try XCTUnwrap(SecondarySurface.Sphere(center: [4,0,0], radiusMetres: 1))
        let loads = [SIMD3<Float>](repeating: [0,0,1], count: 3)
        try guide.advance(pose: pose, seconds: 1.0/60, accelerations: loads, proxies: [sphere],
                          capsules: Array(repeating: off, count: 15), detail: .full)
        let last = guide.posedPositions
        var control = guide
        for bad in [Array(repeating: off, count: 16),
                    [try XCTUnwrap(C(start: .zero, end: .zero, radiusMetres: 1, particles: 0..<4))],
                    [try XCTUnwrap(C(start: .zero, end: .zero, previous: ([21,0,0],.zero),
                                     radiusMetres: 1, particles: 0..<3))]] {
            XCTAssertThrowsError(try guide.advance(pose: pose, seconds: 1.0/60, accelerations: loads,
                proxies: [sphere], capsules: bad, detail: .full, reset: true)) {
                XCTAssertEqual($0 as? SecondarySurface.Failure, .invalidProxy)
            }
            XCTAssertEqual(guide.posedPositions, last)
        }
        try guide.advance(pose: pose, seconds: 1.0/60, accelerations: loads, proxies: [], detail: .full)
        try control.advance(pose: pose, seconds: 1.0/60, accelerations: loads, proxies: [], detail: .full)
        XCTAssertEqual(guide.posedPositions, control.posedPositions)
        let impossible = try XCTUnwrap(C(start: [-1,-1,0], end: [1,-1,0], radiusMetres: 4, particles: 0..<3))
        let failed = try guide.advance(pose: pose, seconds: 1.0/60, accelerations: loads, proxies: [],
                                       capsules: [impossible], detail: .full)
        XCTAssertEqual(failed.outcome, .skinnedFallback)
        XCTAssertGreaterThan(failed.peakCapsuleOverlapsMetres[0], 3)
        XCTAssertEqual(guide.posedPositions, [[0,0,0],[0,-1,0],[1,-1,0]])
        let resumed = try guide.advance(pose: pose, seconds: 1.0/60, accelerations: loads, proxies: [],
                                        capsules: [off], detail: .full)
        XCTAssertEqual(resumed.outcome, .simulated)
        XCTAssertEqual(resumed.peakCapsuleOverlapsMetres, [0])
    }

    func testImpossibleProxyReportsFallbackRatherThanStaleSimulation() throws {
        var patch = try surface(stretch: 0.001)
        let sphere = try XCTUnwrap(SecondarySurface.Sphere(center: [0,0,0], radiusMetres: 3))
        // The first free vertex cannot be both one metre from its fixed
        // root and outside this 3 m proxy. The skinned fallback is explicit.
        let report = try patch.advance(pose: patch.binding.skeleton.restPose, seconds: 1.0/60,
            acceleration: .zero, proxies: [sphere], detail: .full)
        XCTAssertEqual(report.outcome, .skinnedFallback)
        XCTAssertGreaterThan(report.maximumConstraintErrorMetres, 1)
        XCTAssertGreaterThanOrEqual(report.peakProxyOverlapMetres, 2)
        XCTAssertEqual(report.peakPairOverlapMetres, 0)
        XCTAssertEqual(patch.posedPositions, [[0,0,0],[0,-1,0],[1,-1,0]])
        let after = try patch.advance(pose: patch.binding.skeleton.restPose, seconds: 1.0/60,
            acceleration: .zero, proxies: [], detail: .full)
        XCTAssertEqual(after.outcome, .simulated)
    }

    func testAuthoredSeparationPreservesPinAndReportsInfeasiblePairs() throws {
        let bind = try binding()
        var patch = try SecondarySurface(binding: bind, particles: particles,
            edges: [.init(0,1),.init(1,2)], configuration: config(stretch: 0.5),
            separations: [.init(0,2,minimumMetres: 1.5)])
        let report = try patch.advance(pose: bind.skeleton.restPose, seconds: 1/60,
            acceleration: .zero, proxies: [], detail: .full)
        XCTAssertEqual(report.outcome, .simulated)
        XCTAssertEqual(report.collisionVisits, 16)
        XCTAssertGreaterThan(report.peakPairOverlapMetres, 0.08)
        XCTAssertEqual(report.peakProxyOverlapMetres, 0)
        XCTAssertEqual(patch.posedPositions[0], .zero)
        XCTAssertGreaterThanOrEqual(simd_length(patch.posedPositions[2]), 1.49)
        XCTAssertLessThanOrEqual(report.maximumPenetrationMetres, 0.01)
        var impossible = try SecondarySurface(binding: bind, particles: particles,
            edges: [.init(0,1),.init(1,2)], configuration: config(stretch: 0.001),
            separations: [.init(0,1,minimumMetres: 2)])
        let failure = try impossible.advance(pose: bind.skeleton.restPose, seconds: 1/60,
            acceleration: .zero, proxies: [], detail: .reduced)
        XCTAssertEqual(failure.outcome, .skinnedFallback)
        XCTAssertEqual(failure.collisionVisits, 8)
        XCTAssertGreaterThan(failure.maximumConstraintErrorMetres, 0.9)
        XCTAssertEqual(impossible.posedPositions, [[0,0,0],[0,-1,0],[1,-1,0]])
        for invalid in [[SecondarySurface.Separation(0,2,minimumMetres: .nan)],
                        [.init(0,Int.max,minimumMetres: 1)],
                        [.init(0,2,minimumMetres: 1),.init(2,0,minimumMetres: 1)]] {
            XCTAssertThrowsError(try SecondarySurface(binding: bind, particles: particles,
                edges: [.init(0,1),.init(1,2)], configuration: config(), separations: invalid))
        }
    }

    func testInvalidTopologyAndStepAreTransactional() throws {
        let bind = try binding()
        let config = try config()
        XCTAssertThrowsError(try SecondarySurface(binding: bind, particles: particles,
            edges: [.init(1,2)], configuration: config))
        XCTAssertThrowsError(try SecondarySurface(binding: bind, particles: particles,
            edges: [.init(0,1),.init(1,0),.init(1,2)], configuration: config))
        XCTAssertThrowsError(try SecondarySurface(binding: bind, particles: particles,
            edges: [.init(0,Int.max)], configuration: config))
        var guide = try surface()
        let previous = guide.posedPositions
        for seconds in [Double.nan, 0, 1, Double.leastNonzeroMagnitude] {
            XCTAssertThrowsError(try guide.advance(pose: bind.skeleton.restPose, seconds: seconds,
                acceleration: .zero, proxies: [], detail: .full))
            XCTAssertEqual(guide.posedPositions, previous)
        }
        XCTAssertThrowsError(try guide.advance(pose: bind.skeleton.restPose, seconds: 1.0/60,
            acceleration: [.nan,0,0], proxies: [], detail: .full))
        XCTAssertEqual(guide.posedPositions, previous)
        let invalid = try XCTUnwrap(SecondarySurface.Sphere(center: [30,0,0], radiusMetres: 1))
        XCTAssertThrowsError(try guide.advance(pose: bind.skeleton.restPose, seconds: 1.0/60,
            acceleration: .zero, proxies: [invalid], detail: .full))
        XCTAssertEqual(guide.posedPositions, previous)
    }
}

extension SecondarySurfaceTests {
    func testLinearPatchFollowsRotatedFreeParticleWithoutMovingAPinOrReusingStaleMotion() throws {
        var guide = try surface()
        let rig = guide.binding.skeleton
        let spin = simd_quatf(angle: .pi/2,axis: [0,0,1])
        let pose = try XCTUnwrap(rig.pose(localTransforms: [
            XCTUnwrap(Skeleton.Transform(translation: [0.1,0,0], rotationXYZW: spin.vector))]))
        let radii = SIMD3<Float>(repeating: 0.2)
        _ = try guide.advance(pose: pose, seconds: 1/60, acceleration: .zero,proxies: [],detail: .full,reset: true)
        let report = try guide.advance(pose: pose, seconds: 1/60, acceleration: [0,20,0],proxies: [],detail: .full)
        XCTAssertEqual(report.outcome,.simulated)
        XCTAssertNil(guide.linearControl(at: 1,for: rig.restPose,radii: radii))
        XCTAssertNil(guide.linearControl(at: 1,for: pose,radii: .init(repeating: 1.1)))
        XCTAssertNil(guide.linearControl(at: 1,for: pose,radii: [0,1,.nan]))
        XCTAssertNil(guide.linearControl(at: 0,for: pose,radii: radii))
        XCTAssertNil(guide.linearControl(at: 3,for: pose,radii: radii))
        let control = try XCTUnwrap(guide.linearControl(at: 1,for: pose,radii: radii))
        let patch = try XCTUnwrap(SkinContour(controls: [control]))
        let vertices = guide.binding.mesh.vertices
        XCTAssertEqual(try XCTUnwrap(patch.apply(vertices[0])).position,vertices[0].position)
        let corrected = try XCTUnwrap(patch.apply(vertices[1]))
        let expected = guide.posedPositions[1]
        XCTAssertGreaterThan(expected.y,0.001)
        XCTAssertLessThan(simd_distance(spin.act(corrected.position) + [0.1,0,0],expected),0.000_001)
        let reset = try guide.advance(pose: pose,seconds: 1/60,acceleration: .zero,proxies: [],detail: .full,reset: true)
        XCTAssertEqual(reset.outcome,.skinnedReset)
        let zero = try XCTUnwrap(guide.linearControl(at: 1,for: pose,radii: radii))
        let idle = try XCTUnwrap(SkinContour(controls: [zero]))
        XCTAssertEqual(try XCTUnwrap(idle.apply(vertices[1])).position,vertices[1].position)
    }

    func testIllConditionedBasisRejectsDisplacementAndRecovers() throws {
        var guide = try surface()
        let rig = guide.binding.skeleton
        // The z axis does not move these planar points. Its large scale
        // masks a collapsed x axis in an absolute determinant check.
        let pose = try XCTUnwrap(rig.pose(localTransforms: [.init(scale: [1e-7,1,1000])!]))
        try guide.advance(pose: pose, seconds: 1/60, acceleration: .zero, proxies: [], detail: .full, reset: true)
        XCTAssertNil(guide.linearControl(at: 1, for: pose, radii: .init(repeating: 0.2)))
        try guide.advance(pose: rig.restPose, seconds: 1/60, acceleration: .zero, proxies: [], detail: .full, reset: true)
        XCTAssertNotNil(guide.linearControl(at: 1, for: rig.restPose, radii: .init(repeating: 0.2)))
    }

    func testHalfTurnLinearBlendHasNoSafeInverse() throws {
        let initial = try binding()
        let rig = try XCTUnwrap(Skeleton(id: 9,joints: [
            .init(id: 1,parentIndex: nil,restLocal: .init()!),
            .init(id: 2,parentIndex: 0,restLocal: .init()!)
        ],maximumJoints: 2))
        let pair = try XCTUnwrap(SkinBinding.Influences(jointIndices: [0,1,0,0],weights: [0.5,0.5,0,0]))
        let binding = try XCTUnwrap(SkinBinding(skeleton: rig,mesh: initial.mesh,influences: [pair,pair,pair]))
        var guide = try SecondarySurface(binding: binding, particles: particles, edges: [.init(0,1),.init(1,2)],
                                         configuration: config())
        let pose = try XCTUnwrap(rig.pose(localTransforms: [.init()!,.init(rotationXYZW: [0,0,1,0])!]))
        try guide.advance(pose: pose,seconds: 1/60,acceleration: .zero,proxies: [],detail: .full,reset: true)
        XCTAssertNil(guide.linearControl(at: 1,for: pose,radii: .init(repeating: 0.2)))
        try guide.advance(pose: rig.restPose,seconds: 1/60,acceleration: .zero,proxies: [],detail: .full,reset: true)
        XCTAssertNotNil(guide.linearControl(at: 1,for: rig.restPose,radii: .init(repeating: 0.2)))
    }
}
