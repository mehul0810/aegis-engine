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
        XCTAssertEqual(patch.posedPositions, [[0,0,0],[0,-1,0],[1,-1,0]])
        let after = try patch.advance(pose: patch.binding.skeleton.restPose, seconds: 1.0/60,
            acceleration: .zero, proxies: [], detail: .full)
        XCTAssertEqual(after.outcome, .simulated)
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
