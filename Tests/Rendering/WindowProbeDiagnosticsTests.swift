@testable import AegisPlatform
import XCTest
import Foundation

final class WindowProbeDiagnosticsTests: XCTestCase {
    func testGPUFailureReceiptIsSingleBoundedSnapshotAndPersistsAfterCompletion() throws {
        var diagnostics = WindowProbeDiagnostics()
        XCTAssertNil(diagnostics.lastGPUFailure)
        XCTAssertFalse(diagnostics.report.contains("Last GPU failure receipt"))
        diagnostics.record(.submitted)
        diagnostics.record(.workOnlySubmitted)
        diagnostics.record(.gpuFailed)
        let first = try XCTUnwrap(diagnostics.lastGPUFailure)
        XCTAssertEqual(first.schemaVersion, 1)
        XCTAssertEqual(first.kind, .gpuCommandCompletionFailed)
        XCTAssertEqual(first.observedSceneSubmissions, 1)
        XCTAssertEqual(first.observedWorkOnlySubmissions, 1)
        XCTAssertEqual(first.pendingCompletions, 1)
        diagnostics.record(.gpuCompleted)
        XCTAssertEqual(diagnostics.lastGPUFailure, first)
        XCTAssertEqual(diagnostics.pendingGPUCompletions, 0)
        let data = try JSONEncoder().encode(first)
        XCTAssertLessThan(data.count, 256)
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(decoded.keys), Set(["schemaVersion", "kind", "observedFailedCommands",
                                               "observedSceneSubmissions", "observedWorkOnlySubmissions",
                                               "pendingCompletions"]))
        XCTAssertEqual(decoded["kind"] as? String, "gpuCommandCompletionFailed")
        XCTAssertTrue(diagnostics.report.contains("Last GPU failure receipt:"))
        for _ in 0..<10_000 { diagnostics.record(.gpuFailed) }
        XCTAssertEqual(diagnostics.lastGPUFailure?.observedFailedCommands, 10_001)
        XCTAssertEqual(diagnostics.lastGPUFailure?.pendingCompletions, 0)
        XCTAssertLessThan(try JSONEncoder().encode(XCTUnwrap(diagnostics.lastGPUFailure)).count, 256)
    }

    func testWorkOnlyCommandsDoNotExpectPresentationCallbacks() {
        var diagnostics = WindowProbeDiagnostics()
        diagnostics.record(.workOnlySubmitted)
        XCTAssertEqual(diagnostics.pendingGPUCompletions, 1)
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 0)
        XCTAssertFalse(diagnostics.recordPresentation(1))
        diagnostics.record(.gpuCompleted)
        XCTAssertEqual(diagnostics.pendingGPUCompletions, 0)
        XCTAssertEqual(diagnostics.presented, 0)
    }

    func testOrdinarySmokeNeedsThreeFinitePositivePresentationTimestamps() {
        var diagnostics = WindowProbeDiagnostics()
        for timestamp in [0, -0.0, -1, .nan, .infinity, -.infinity] as [Double] {
            diagnostics.record(.submitted)
            XCTAssertFalse(diagnostics.recordPresentation(timestamp))
        }
        XCTAssertEqual(diagnostics.presented, 0)
        XCTAssertFalse(diagnostics.enoughPresentations)
        XCTAssertEqual(diagnostics.callbacks, 6)
        XCTAssertEqual(diagnostics.zeroTimestamp, 2)
        XCTAssertEqual(diagnostics.invalidTimestamp, 4)
        diagnostics.record(.submitted)
        XCTAssertTrue(diagnostics.recordPresentation(1.25))
        XCTAssertEqual(diagnostics.presented, 1)
        XCTAssertFalse(diagnostics.enoughPresentations)
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 0)
        for (index, timestamp) in [1.5, 2.0].enumerated() {
            diagnostics.record(.submitted)
            XCTAssertTrue(diagnostics.recordPresentation(timestamp))
            XCTAssertEqual(diagnostics.enoughPresentations, index == 1)
        }
        XCTAssertEqual(diagnostics.acceptedPresentations, 3)
    }

    func testStageCountersSeparatePendingAndFailedWork() {
        var diagnostics = WindowProbeDiagnostics()
        for event: WindowProbeDiagnostics.Event in [.draw, .draw, .draw, .draw, .invalidSize, .noSlot,
                                                    .noRenderPass, .noDrawable, .invalidAttachments, .invalidSceneUpdate, .noCommand, .encodingFailed,
                                                    .submitted, .submitted, .submitted, .gpuCompleted, .gpuFailed] {
            diagnostics.record(event)
        }
        XCTAssertFalse(diagnostics.recordPresentation(0))
        XCTAssertTrue(diagnostics.recordPresentation(3))
        XCTAssertEqual(diagnostics.draws, 4)
        XCTAssertEqual(diagnostics.pendingGPUCompletions, 1)
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 1)
        XCTAssertEqual(diagnostics.presented, 1)
        XCTAssertTrue(diagnostics.report.contains("zero (not presented or dropped): 1"))
        XCTAssertTrue(diagnostics.report.contains("presentation callbacks not yet observed by probe: 1"))
        XCTAssertTrue(diagnostics.report.contains("GPU failed: 1"))
        XCTAssertTrue(diagnostics.report.contains("invalid frame attachments: 1"))
        XCTAssertTrue(diagnostics.report.contains("rejected scene updates: 1"))
    }

    func testReplayProbeRequiresDistinctIdentitiesFromPresentedDrawables() {
        var diagnostics = WindowProbeDiagnostics(requiresReplayIdentity: true)
        let samples: [(Double, UInt64?)] = [(1, nil), (2, 1), (3, 1), (0, 2), (4, 3)]
        for (timestamp, step) in samples {
            diagnostics.record(.submitted)
            diagnostics.recordPresentation(timestamp, routeFrameID: step)
        }
        XCTAssertEqual(diagnostics.presented, 4)
        XCTAssertEqual(diagnostics.acceptedPresentations, 2)
        XCTAssertFalse(diagnostics.enoughPresentations)
        diagnostics.record(.submitted)
        XCTAssertTrue(diagnostics.recordPresentation(4, routeFrameID: 2))
        XCTAssertEqual(diagnostics.acceptedPresentations, 2)
        XCTAssertFalse(diagnostics.enoughPresentations)
        diagnostics.record(.submitted)
        XCTAssertTrue(diagnostics.recordPresentation(5, routeFrameID: 2))
        XCTAssertEqual(diagnostics.acceptedPresentations, 3)
        XCTAssertTrue(diagnostics.enoughPresentations)
    }

    func testDroppedDrawableWhileHiddenBreaksReplayBinding() async {
        await MainActor.run {
            let probe = WindowProbe(replayCount: 32, bindDisplay: true)
            let mode = WindowProbeDiagnostics.Surface(displayID: 5, modeWidth: 3840, modeHeight: 2160,
                                                      width: 2400, height: 1520, hz: 60, scale: 2)
            probe.surface = { mode }
            XCTAssertTrue(probe.checkDisplay())
            probe.surface = { nil }
            probe.record(.submitted)
            XCTAssertFalse(probe.recordDrawable(0, tagged: true))
            XCTAssertEqual(probe.diagnostics.zeroTimestamp, 1)
            probe.surface = { mode }
            probe.record(.submitted)
            XCTAssertFalse(probe.recordDrawable(1, tagged: true))
            XCTAssertTrue(probe.diagnostics.bindingLost)
        }
    }

    func testBindingLossRequiresANewProbe() {
        let mode = WindowProbeDiagnostics.Surface(displayID: 5, modeWidth: 3840, modeHeight: 2160,
                                                  width: 2400, height: 1520, hz: 60, scale: 2)
        let other = WindowProbeDiagnostics.Surface(displayID: 6, modeWidth: 3840, modeHeight: 2160,
                                                   width: 2400, height: 1520, hz: 60, scale: 2)
        for bad in [nil, other] {
            var probe = WindowProbeDiagnostics(requiresReplayIdentity: true)
            XCTAssertFalse(probe.observeSurface(nil))
            XCTAssertTrue(probe.observeSurface(mode))
            XCTAssertTrue(probe.observeSurface(mode))
            XCTAssertFalse(probe.observeSurface(bad))
            XCTAssertFalse(probe.observeSurface(mode))
            XCTAssertTrue(probe.bindingLost)
        }
    }

    func testRigidReplayCannotCreditAnUnfinishedOrMisorderedCommand() async {
        await MainActor.run {
            typealias Sample = WindowProbeDiagnostics.PoseSubmission
            var probe = WindowProbeDiagnostics(requiresReplayIdentity: true)
            for (id, end, display) in [(0, 2.0, 3.0), (1, 4.0, 3.0)] {
                let sample = Sample(step: UInt64(id), registered: 1)
                sample.present(at: display)
                sample.complete(start: 1.1, end: end)
                probe.recordJoin(sample)
            }
            XCTAssertEqual(probe.acceptedPresentations, 0)
        }
    }

    func testPoseJoinRequiresBothCallbacksOnOneSubmissionAndValidTimes() async {
        await MainActor.run {
            typealias Pose = WindowProbeDiagnostics.PoseSubmission
            var probe = WindowProbeDiagnostics(requiresReplayIdentity: true)
            let lost = Pose(step: 1, registered: 10)
            lost.complete(start: 10.1, end: 10.2)
            let other = Pose(step: 1, registered: 10)
            other.present(at: 10.3)
            probe.recordJoin(lost)
            probe.recordJoin(other)
            for (start, end, presented) in [(9, 10.2, 10.3), (10.1, 10.1, 10.3), (10.1, Double.nan, 10.3),
                                             (10.1, 10.2, 0), (10.1, 10.2, 9), (10.1, 10.2, Double.infinity)] {
                let bad = Pose(step: 2, registered: 10)
                bad.complete(start: start, end: end)
                bad.present(at: presented)
                probe.recordJoin(bad)
            }
            XCTAssertEqual(probe.acceptedPresentations, 0)
            lost.present(at: 10.3)
            probe.recordJoin(lost)
            probe.recordJoin(lost)
            let first = Pose(step: 2, registered: 11)
            first.present(at: 11.3)
            probe.recordJoin(first)
            XCTAssertEqual(probe.acceptedPresentations, 1)
            first.complete(start: 11.1, end: 11.2)
            probe.recordJoin(first)
            let duplicate = Pose(step: 3, registered: 11)
            duplicate.complete(start: 11.1, end: 11.2)
            duplicate.present(at: 11.3)
            probe.recordJoin(duplicate)
            XCTAssertFalse(probe.enoughPresentations)
            for i in 4...16 {
                let sample = Pose(step: UInt64(i), registered: 10)
                sample.present(at: Double(i + 10))
                sample.complete(start: 12, end: 12.1)
                probe.recordJoin(sample)
            }
            XCTAssertEqual(probe.joinedPoses.map(\.step), [1,2,4])
            XCTAssertTrue(probe.enoughPresentations)
        }
    }

    func testDisplayContextDistinguishesUnavailableFromZeroAndOcclusion() {
        XCTAssertEqual(WindowProbeDiagnostics.displayReport(activeDisplays: nil, hasScreen: nil, visible: nil),
                       "Active drawable displays: unavailable; window screen: unavailable; window occlusion state: unavailable.")
        XCTAssertEqual(WindowProbeDiagnostics.displayReport(activeDisplays: 0, hasScreen: false, visible: false),
                       "Active drawable displays: 0; window screen: unavailable; window occlusion state: not visible.")
        XCTAssertEqual(WindowProbeDiagnostics.displayReport(activeDisplays: 1, hasScreen: true, visible: true),
                       "Active drawable displays: 1; window screen: associated; window occlusion state: visible.")
    }

    func testNoWorkOrLateCallbacksNeverBecomePresentations() {
        var diagnostics = WindowProbeDiagnostics()
        XCTAssertEqual(diagnostics.presented, 0)
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 0)
        XCTAssertFalse(diagnostics.recordPresentation(1))
        XCTAssertEqual(diagnostics.unexpectedCallbacks, 1)
        XCTAssertEqual(diagnostics.presented, 0)
        diagnostics.record(.submitted)
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 1)
        XCTAssertEqual(diagnostics.presented, 0)
        XCTAssertTrue(diagnostics.recordPresentation(1))
        XCTAssertEqual(diagnostics.pendingPresentationCallbacks, 0)
        XCTAssertEqual(diagnostics.presented, 1)
    }
}
