import AegisCore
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
