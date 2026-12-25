import AegisCore
import AegisMetal
import XCTest

final class CinematicCameraOpticsTests: XCTestCase {
    private let view = SceneRenderIdentifier(rawValue: 1)!
    private let origin = WorldPosition(meters: [0, 0, 0])!

    private func key(width: Int, height: Int = 1, cut: UInt64 = 1,
                     origin: WorldPosition? = nil) throws -> TemporalHistoryFrameKey {
        try XCTUnwrap(TemporalHistoryFrameKey(view: view, width: width, height: height,
                                              worldOrigin: origin ?? self.origin, cameraCutEpoch: cut))
    }

    private func field(current: TemporalHistoryFrameKey, previous: TemporalHistoryFrameKey,
                       sequence: UInt64 = 2, vectors: [SIMD2<Float>?]) throws -> CinematicCameraOptics.MotionField {
        try XCTUnwrap(CinematicCameraOptics.MotionField(current: current, previous: previous,
            currentSequence: sequence, previousSequence: sequence - 1, vectors: vectors))
    }

    func testShutterLengthAndFocusPlaneParameters() throws {
        let shutter = try XCTUnwrap(CinematicCameraOptics.Shutter(angleDegrees: 180,
            maximumLengthPixels: 8, maximumTaps: 9))
        XCTAssertEqual(shutter.displacement([8, 0]), [4, 0])
        XCTAssertEqual(shutter.displacement([64, 0]), [8, 0])
        XCTAssertEqual(shutter.displacement([-.greatestFiniteMagnitude, 0]), [-8, 0])
        XCTAssertNil(shutter.displacement([.nan, 0]))
        let focus = try XCTUnwrap(CinematicCameraOptics.Focus(focalLengthMM: 50, fNumber: 1.4,
            sensorWidthMM: 36, focusDistanceMetres: 2, maximumRadiusPixels: 8, rings: 2))
        XCTAssertEqual(focus.radius(viewDepthMetres: 2, width: 100), 0)
        XCTAssertGreaterThan(try XCTUnwrap(focus.radius(viewDepthMetres: 0.3, width: 100)), 5)
        XCTAssertEqual(focus.radius(viewDepthMetres: 0.001, width: 100), 8)
        XCTAssertGreaterThan(try XCTUnwrap(focus.radius(viewDepthMetres: 8, width: 100)), 0)
        XCTAssertNil(focus.radius(viewDepthMetres: .infinity, width: 100))
        XCTAssertNil(CinematicCameraOptics.Focus(focalLengthMM: 300, fNumber: 1,
            sensorWidthMM: 36, focusDistanceMetres: 0.1, maximumRadiusPixels: 8, rings: 1))
    }

    func testMotionRejectsDifferentSurfaceAndInvalidHistoryIncludingStaleEqualKeys() throws {
        let current = try key(width: 5)
        let previous = current
        let shutter = try XCTUnwrap(CinematicCameraOptics.Shutter(angleDegrees: 180,
            maximumLengthPixels: 8, maximumTaps: 9))
        let optics = try XCTUnwrap(CinematicCameraOptics(shutter: shutter, absoluteDepthToleranceMetres: 0.01,
                                                       relativeDepthTolerance: 0.01))
        let field = try field(current: current, previous: previous, vectors: [nil, nil, nil, [-4, 0], nil])
        let color: [SIMD3<Float>] = [.zero, [0, 1, 0], [1, 0, 0], .zero, .zero]
        let depth: [Float?] = [2, 1, 2, 2, 2]
        let shared = TemporalSurfaceIdentifier(instance: view, generation: 1, primitive: 1)
        let other = TemporalSurfaceIdentifier(instance: view, generation: 2, primitive: 1)
        let surfaces: [TemporalSurfaceIdentifier?] = [shared, other, shared, shared, shared]
        func process(current frame: TemporalHistoryFrameKey? = nil, sequence: UInt64 = 2,
                     priorSequence: UInt64? = 1, invalidation: TemporalHistoryResetReason? = nil,
                     reduced: Bool = false, budget: Int = 80) throws -> CinematicCameraOptics.Result {
            try XCTUnwrap(optics.process(radiance: color, linearDepthMetres: depth, surfaces: surfaces,
                current: frame ?? current, previous: previous, currentSequence: sequence, previousSequence: priorSequence,
                motion: field, invalidation: invalidation, reducedMotion: reduced, maximumWorkingBytes: budget))
        }
        let visible = try process()
        XCTAssertEqual(visible.history, .framesCompatible)
        XCTAssertEqual(visible.motionStatus, .sampled)
        XCTAssertEqual(visible.motionPixels, 1)
        XCTAssertEqual(visible.maximumMotionLength, 2)
        XCTAssertEqual(visible.radiance[3], [0.5, 0, 0])
        XCTAssertEqual(visible.radiance[1], color[1])
        let cut = try process(current: key(width: 5, cut: 2), budget: 0)
        XCTAssertEqual(cut.history, .currentFrameOnly(.cameraCut))
        XCTAssertEqual(cut.motionStatus, .historyUnavailable)
        XCTAssertEqual(cut.radiance, color)
        let shifted = try process(current: key(width: 5, origin: WorldPosition(meters: [1, 0, 0])!), budget: 0)
        XCTAssertEqual(shifted.history, .currentFrameOnly(.worldOriginChanged))
        XCTAssertEqual(shifted.radiance, color)
        let skipped = try process(sequence: 3, priorSequence: 1, budget: 0)
        XCTAssertEqual(skipped.history, .currentFrameOnly(.skippedFrame))
        let stale = try process(sequence: 3, priorSequence: 2, budget: 0)
        XCTAssertEqual(stale.history, .framesCompatible)
        XCTAssertEqual(stale.motionStatus, .fieldUnavailable)
        XCTAssertEqual(stale.radiance, color)
        let comfort = try process(reduced: true, budget: 0)
        XCTAssertEqual(comfort.motionStatus, .reducedMotion)
        XCTAssertEqual(comfort.radiance, color)
        XCTAssertEqual(try process(invalidation: .submissionFailed, budget: 0).radiance, color)
        XCTAssertNil(optics.process(radiance: color, linearDepthMetres: depth, surfaces: surfaces,
            current: current, previous: previous, currentSequence: 2, previousSequence: 1,
            motion: field, reducedMotion: false, maximumWorkingBytes: 79))
    }

    func testFocusBlursNearPlaneWithoutPullingSharpForegroundOrBackgroundAcrossDepthEdge() throws {
        let current = try key(width: 64)
        let focus = try XCTUnwrap(CinematicCameraOptics.Focus(focalLengthMM: 50, fNumber: 1.4,
            sensorWidthMM: 36, focusDistanceMetres: 2, maximumRadiusPixels: 8, rings: 2))
        let optics = try XCTUnwrap(CinematicCameraOptics(focus: focus, absoluteDepthToleranceMetres: 0.01,
                                                       relativeDepthTolerance: 0.01))
        var colors = Array(repeating: SIMD3<Float>.zero, count: 64)
        colors[10] = [1, 0, 0]
        colors[32] = [0, 1, 0]
        var depth = Array<Float?>(repeating: 0.3, count: 32) + Array<Float?>(repeating: 2, count: 32)
        depth[0] = nil
        let result = try XCTUnwrap(optics.process(radiance: colors, linearDepthMetres: depth, surfaces: nil,
            current: current, previous: nil, currentSequence: 0, previousSequence: nil, motion: nil,
            reducedMotion: true, maximumWorkingBytes: 64 * MemoryLayout<SIMD3<Float>>.stride))
        XCTAssertGreaterThan(result.focusPixels, 0)
        XCTAssertGreaterThan(result.maximumFocusRadius, 0)
        XCTAssertLessThan(result.radiance[10].x, 1)
        XCTAssertEqual(result.radiance[32], colors[32])
        XCTAssertEqual(result.radiance[31].y, 0)
        XCTAssertEqual(result.radiance[0], colors[0])
        depth[0] = .nan
        XCTAssertNil(optics.process(radiance: colors, linearDepthMetres: depth, surfaces: nil,
            current: current, previous: nil, currentSequence: 0, previousSequence: nil, motion: nil,
            reducedMotion: false, maximumWorkingBytes: .max))
    }

    func testResizeAndMotionFieldAdmissionAreIndependentOfCameraOptics() throws {
        let prior = try key(width: 5)
        let resized = try key(width: 6)
        XCTAssertNil(CinematicCameraOptics.MotionField(current: prior, previous: prior,
            currentSequence: 3, previousSequence: 1, vectors: Array<SIMD2<Float>?>(repeating: SIMD2<Float>.zero, count: 5)))
        XCTAssertNil(CinematicCameraOptics.MotionField(current: prior, previous: prior,
            currentSequence: 2, previousSequence: 1, vectors: [[.nan, 0], nil, nil, nil, nil]))
        let shutter = try XCTUnwrap(CinematicCameraOptics.Shutter(angleDegrees: 360,
            maximumLengthPixels: 4, maximumTaps: 5))
        let optics = try XCTUnwrap(CinematicCameraOptics(shutter: shutter, absoluteDepthToleranceMetres: 0,
                                                       relativeDepthTolerance: 0))
        let color = Array(repeating: SIMD3<Float>(1, 0, 0), count: 6)
        let result = try XCTUnwrap(optics.process(radiance: color, linearDepthMetres: Array<Float?>(repeating: 1, count: 6),
            surfaces: nil, current: resized, previous: prior, currentSequence: 2, previousSequence: 1,
            motion: nil, reducedMotion: false, maximumWorkingBytes: 0))
        XCTAssertEqual(result.history, .currentFrameOnly(.resize))
        XCTAssertEqual(result.motionStatus, .historyUnavailable)
        XCTAssertEqual(result.radiance, color)
    }
}
