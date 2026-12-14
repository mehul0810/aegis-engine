import AegisCore
import AegisMetal
import XCTest
import simd

final class TemporalHistoryContractTests: XCTestCase {
    private let view = SceneRenderIdentifier(rawValue: 1)!
    private let otherView = SceneRenderIdentifier(rawValue: 2)!
    private let origin = WorldPosition(meters: [1_000_000, -250, 40])!

    private func key(view: SceneRenderIdentifier? = nil, width: Int = 128, height: Int = 72,
                     origin: WorldPosition? = nil, cameraCutEpoch: UInt64 = 3) -> TemporalHistoryFrameKey {
        TemporalHistoryFrameKey(view: view ?? self.view, width: width, height: height,
                                worldOrigin: origin ?? self.origin, cameraCutEpoch: cameraCutEpoch)!
    }

    func testSkinnedVertexMotionRemovesJitterAndRejectsDiscontinuities() throws {
        func make(_ x: Float, _ shift: Float, generation: UInt64 = 1, cut: UInt64 = 1) -> SkinnedVertexHistory? {
            SkinnedVertexHistory(frame: key(cameraCutEpoch: cut), generation: generation,
                                 points: [[x,0,0.5,1], [2,0,0.5,1]], projection: matrix_identity_float4x4,
                                 jitter: [shift,-shift])
        }
        let current = try XCTUnwrap(make(0.25, 0.25))
        let old = try XCTUnwrap(make(0,-0.25))
        let motion = try XCTUnwrap(current.motion(from: old))
        XCTAssertEqual(motion[0], [-16,0])
        XCTAssertNil(motion[1])
        XCTAssertNil(current.motion(from: nil))
        XCTAssertNil(current.motion(from: old, invalidation: .submissionFailed))
        XCTAssertNil(current.motion(from: make(0,0,generation: 2)))
        XCTAssertNil(current.motion(from: make(0,0,cut: 2)))
        XCTAssertNil(make(.nan,0))
        XCTAssertNil(make(0,0.5))
        XCTAssertEqual(current.motion(from: current)?[0], .zero)
    }

    func testFrameContinuityFallsBackAfterViewResizeOriginAndCameraCutChanges() {
        let previous = key()
        XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: nil, current: previous), .currentFrameOnly(.initial))
        XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: previous, current: key()), .framesCompatible)
        XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: previous, current: key(view: otherView)),
                       .currentFrameOnly(.viewChanged))
        XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: previous, current: key(width: 256)),
                       .currentFrameOnly(.resize))
        XCTAssertEqual(TemporalHistoryContract.frameDecision(
            previous: previous, current: key(origin: WorldPosition(meters: [1_000_001, -250, 40])!)),
            .currentFrameOnly(.worldOriginChanged))
        XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: previous, current: key(cameraCutEpoch: 4)),
                       .currentFrameOnly(.cameraCut))
    }

    func testExplicitFailureAndSkippedFrameAlwaysUseCurrentFrame() {
        let previous = key()
        for reason in [TemporalHistoryResetReason.skippedFrame, .streamedSceneChanged, .submissionFailed, .invalidInput] {
            XCTAssertEqual(TemporalHistoryContract.frameDecision(previous: previous, current: previous,
                                                                  invalidation: reason), .currentFrameOnly(reason))
        }
        XCTAssertNil(TemporalHistoryFrameKey(view: view, width: 0, height: 72,
                                             worldOrigin: origin, cameraCutEpoch: 3))
        XCTAssertNil(TemporalHistoryFrameKey(view: view, width: 16_385, height: 72,
                                             worldOrigin: origin, cameraCutEpoch: 3))
    }

    func testNewlyRevealedSurfacesAndChangedMeshGenerationsRejectHistory() {
        let stable = TemporalSurfaceIdentifier(instance: view, generation: 4, primitive: 8)
        // Same instance and primitive index after an LOD/mesh replacement, with a new topology generation.
        let replaced = TemporalSurfaceIdentifier(instance: view, generation: 5, primitive: 8)
        XCTAssertEqual(sample(current: stable, previous: nil), .currentFrameOnly(.newlyRevealed))
        XCTAssertEqual(sample(current: stable, previous: replaced), .currentFrameOnly(.surfaceChanged))
        XCTAssertEqual(sample(current: nil, previous: stable), .currentFrameOnly(.unsupportedCurrentSurface))
        XCTAssertEqual(sample(current: stable, previous: stable), .eligibleBySampledGeometry)
    }

    func testSampleEligibilityFailsClosedForViewportSubpixelAndDepthErrors() {
        let stable = TemporalSurfaceIdentifier(instance: view, generation: 4, primitive: 8)
        XCTAssertEqual(sample(current: stable, previous: stable, pixel: [-0.01, 3.5], center: [0.5, 3.5]),
                       .currentFrameOnly(.outsideViewport))
        XCTAssertEqual(sample(current: stable, previous: stable, pixel: [4.7, 3.5], center: [4.5, 3.5]),
                       .currentFrameOnly(.subpixelMismatch))
        XCTAssertEqual(sample(current: stable, previous: stable, projectedDepth: .nan),
                       .currentFrameOnly(.invalidDepth))
        XCTAssertEqual(sample(current: stable, previous: stable, sampledDepth: 0.75),
                       .currentFrameOnly(.depthMismatch))
        XCTAssertEqual(sample(current: stable, previous: stable, height: 16_385),
                       .currentFrameOnly(.invalidInput))
    }

    private func sample(current: TemporalSurfaceIdentifier?, previous: TemporalSurfaceIdentifier?,
                        pixel: SIMD2<Float> = [4.6, 3.4], center: SIMD2<Float> = [4.5, 3.5],
                        projectedDepth: Float = 0.25, sampledDepth: Float = 0.250005,
                        width: Int = 128, height: Int = 72)
        -> TemporalHistorySampleDecision {
        TemporalHistoryContract.sampleDecision(currentSurface: current, previousSurface: previous,
                                               reprojectedPreviousPixel: pixel, sampledPreviousPixelCenter: center,
                                               projectedPreviousDepth: projectedDepth, sampledPreviousDepth: sampledDepth,
                                               width: width, height: height)
    }
}
