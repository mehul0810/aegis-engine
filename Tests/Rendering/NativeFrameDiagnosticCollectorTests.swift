@testable import AegisPlatform
import Dispatch
import Foundation
import XCTest

final class NativeFrameDiagnosticCollectorTests: XCTestCase {
    func testFreshFramesRepeatAndDisorderedActualCallbacksReachLedgerCLI() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let first = try XCTUnwrap(render(collector, routeFrameID: 1, elapsed: 60.0,
                                        cpuStart: 100.0, gpuStart: 20.0))
        let second = try XCTUnwrap(render(collector, routeFrameID: 2, elapsed: 150.0,
                                         cpuStart: 200.0, gpuStart: 300.0))
        let third = try XCTUnwrap(render(collector, routeFrameID: 3, elapsed: 239.8,
                                        cpuStart: 400.0, gpuStart: 500.0))
        let repeated = try XCTUnwrap(collector.recordRepeat(of: third.frame, elapsedSeconds: 239.9,
                                                            drawableWidth: 1920, drawableHeight: 1080))

        XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(third.presentationToken, at: 239.95))
        XCTAssertTrue(collector.recordPresented(second.presentationToken, at: 150.05))
        XCTAssertTrue(collector.recordPresented(repeated, at: 239.97))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertTrue(report.finalized)
        XCTAssertTrue(report.captureEvidenceComplete)
        XCTAssertEqual(report.acceptedSubmissions, 4)
        XCTAssertEqual(report.renderedFrames, 3)
        XCTAssertEqual(report.presentationRequests, 4)
        XCTAssertEqual(report.callbacksReceived, 4)
        XCTAssertEqual(report.droppedEvents, 0)
        XCTAssertEqual(report.missingGPUCompletions, 0)
        XCTAssertEqual(report.missingPixelDigests, 0)

        let events = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        let header = try XCTUnwrap(events.first)
        XCTAssertEqual(header["evidenceScope"] as? String, "synthetic")
        XCTAssertEqual(header["hostProfile"] as? String, "synthetic")
        XCTAssertEqual(header["routeSha256"] as? String, String(repeating: "d", count: 64))
        XCTAssertEqual(header["workloadSha256"] as? String, String(repeating: "e", count: 64))
        XCTAssertEqual((header["source"] as? [String: Any])?["buildId"] as? String,
                       "synthetic-native-collector-v1")
        XCTAssertEqual(events.compactMap { $0["type"] as? String },
                       ["render", "render", "render", "repeat", "presented", "presented",
                        "presented", "presented", "summary"])
        let renders = events.filter { $0["type"] as? String == "render" }
        XCTAssertEqual(renders.compactMap { $0["frameId"] as? Int }, [1, 2, 3])
        XCTAssertEqual(renders[0]["cpuStartSeconds"] as? Double, 100.0)
        XCTAssertEqual(renders[0]["gpuStartSeconds"] as? Double, 20.0)
        let repeatEvent = try XCTUnwrap(events.first { $0["type"] as? String == "repeat" })
        XCTAssertEqual(repeatEvent["frameId"] as? Int, 3)
        XCTAssertEqual(repeatEvent["routeFrameId"] as? String, "route-3")

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertTrue(produced.evidence["captureEvidenceComplete"] as? Bool ?? false)
        XCTAssertEqual(produced.evidence["evidenceScope"] as? String, "synthetic")
        XCTAssertEqual(produced.evidence["hostProfile"] as? String, "synthetic")
        XCTAssertEqual(produced.evidence["performanceTargets"] as? String, "unverified")
        let counts = try XCTUnwrap(produced.evidence["counts"] as? [String: Any])
        XCTAssertEqual(counts["callbackReceiptOrderDisorderCount"] as? Int, 1)
        XCTAssertEqual(counts["repeatedFramePresentations"] as? Int, 1)
        XCTAssertEqual(counts["renderedFrames"] as? Int, 3)
        XCTAssertEqual(counts["presentationRequests"] as? Int, 4)
    }

    func testMissingGPUAndPresentationStayMissingInTheLedger() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let missing = try XCTUnwrap(collector.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 1280, internalHeight: 720, outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertEqual(missing.presentationToken.value, 1)
        let complete = try XCTUnwrap(render(collector, routeFrameID: 2, elapsed: 239.8,
                                           cpuStart: 400.0, gpuStart: 500.0))
        XCTAssertTrue(collector.recordPresented(complete.presentationToken, at: 239.95))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        let renderEvent = try XCTUnwrap(jsonLines(XCTUnwrap(report.ledgerJSONL))
            .first { $0["type"] as? String == "render" })
        XCTAssertTrue(renderEvent["gpuStartSeconds"] is NSNull)
        XCTAssertTrue(renderEvent["gpuEndSeconds"] is NSNull)
        XCTAssertEqual(renderEvent["presentationToken"] as? String, "present-1")

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        let codes = Set(diagnostics.compactMap { $0["code"] as? String })
        XCTAssertTrue(codes.contains("gpu_timing_missing"))
        XCTAssertTrue(codes.contains("missing_callbacks"))
        XCTAssertFalse(produced.evidence["captureEvidenceComplete"] as? Bool ?? true)
    }

    func testZeroGPUStartTimestampIsRejectedAndRemainsMissing() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let receipt = try XCTUnwrap(collector.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 1280, internalHeight: 720, outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))

        XCTAssertFalse(collector.recordGPUCompletion(for: receipt.frame, startSeconds: 0, endSeconds: 0.003))
        XCTAssertTrue(collector.recordPresented(receipt.presentationToken, at: 60.05))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.invalidPairs, 1)
        XCTAssertEqual(report.droppedEvents, 1)

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        let codes = Set(diagnostics.compactMap { $0["code"] as? String })
        XCTAssertTrue(codes.contains("gpu_timing_missing"))
        XCTAssertTrue(codes.contains("terminal_summary_invalidpairs_nonzero"))
    }

    func testDuplicateCallbackDoesNotBecomeARepeatPresentationRequest() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let first = try XCTUnwrap(render(collector, routeFrameID: 1, elapsed: 60.0,
                                        cpuStart: 100.0, gpuStart: 20.0))
        let last = try XCTUnwrap(render(collector, routeFrameID: 2, elapsed: 239.8,
                                       cpuStart: 400.0, gpuStart: 500.0))
        XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(last.presentationToken, at: 239.95))
        XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.06))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.presentationRequests, 2)
        XCTAssertEqual(report.callbacksReceived, 3)
        XCTAssertEqual(report.missingPresentationCallbacks, 0)
        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        XCTAssertTrue(diagnostics.contains { $0["code"] as? String == "duplicate_callbacks_for_presentation_token" })
        XCTAssertEqual((produced.evidence["counts"] as? [String: Any])?["presentationRequests"] as? Int, 2)
    }

    func testCapacityOverflowIsReportedAndTheLedgerFailsClosed() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata(),
                                                           limits: .init(maximumRequests: 2))
        let first = try XCTUnwrap(render(collector, routeFrameID: 1, elapsed: 60.0,
                                        cpuStart: 100.0, gpuStart: 20.0))
        let second = try XCTUnwrap(render(collector, routeFrameID: 2, elapsed: 239.8,
                                         cpuStart: 400.0, gpuStart: 500.0))
        XCTAssertNil(render(collector, routeFrameID: 3, elapsed: 200.0,
                           cpuStart: 300.0, gpuStart: 400.0))
        XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(second.presentationToken, at: 239.95))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.droppedEvents, 1)
        XCTAssertEqual(report.droppedSubmissions, 1)
        XCTAssertNil(collector.finish(), "Finalization is one-shot")
        let summary = try XCTUnwrap(jsonLines(XCTUnwrap(report.ledgerJSONL)).last)
        XCTAssertEqual(summary["excludedSubmissions"] as? Int, 1)

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        XCTAssertTrue(diagnostics.contains { $0["code"] as? String == "terminal_summary_excludedsubmissions_nonzero" })
    }

    func testEmptyFinalizedCaptureCannotClaimCompleteEvidence() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let report = try XCTUnwrap(collector.finish())

        XCTAssertTrue(report.finalized)
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.acceptedSubmissions, 0)
        XCTAssertEqual(report.renderedFrames, 0)
        XCTAssertFalse(report.frameWindowCovered)
        XCTAssertFalse(report.presentationWindowCovered)
        XCTAssertNotNil(report.ledgerJSONL)
        XCTAssertNil(collector.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 1280, internalHeight: 720, outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertEqual(collector.postCutoffRejections, 1)
        XCTAssertEqual(report.droppedEvents, 0, "Post-cutoff calls do not alter the frozen report")
    }

    func testFinalizationWaitsForAdmittedLossAccountingAndSeparatesPostCutoffCalls() throws {
        let gate = NativeFrameDiagnosticAdmissionGate()
        XCTAssertTrue(gate.enter())
        XCTAssertTrue(gate.closeAdmissions())
        XCTAssertFalse(gate.enter())
        XCTAssertEqual(gate.postCutoffRejections, 1)

        let activeCallObserved = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let snapshot = LossSnapshotBox()
        DispatchQueue.global().async {
            snapshot.store(gate.waitForDrainAndSnapshot(onActiveCallObserved: { activeCallObserved.signal() }))
            completed.signal()
        }

        XCTAssertEqual(activeCallObserved.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(completed.wait(timeout: .now() + 0.05), .timedOut,
                       "Finalization waits for already-admitted calls")
        // This represents a failed try-lock call that had entered before the cutoff and is
        // still recording its paired loss counters.
        gate.noteDrop(submission: true)
        gate.leave()

        XCTAssertEqual(completed.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(snapshot.value, .init(events: 1, submissions: 1))
        XCTAssertEqual(gate.postCutoffRejections, 1)
    }

    func testMetalBridgeKeepsGPUAndPresentedClocksSeparateWhenCallbacksReorder() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let bridge = NativeFrameDiagnosticMetalBridge(collector: collector, routeStartHostTime: 1_000.0)
        let first = try XCTUnwrap(renderWithoutGPU(collector, routeFrameID: 41,
                                                   elapsed: 60.0, cpuStart: 1_060.0))
        let second = try XCTUnwrap(renderWithoutGPU(collector, routeFrameID: 42,
                                                    elapsed: 239.8, cpuStart: 1_239.8))
        let repeated = try XCTUnwrap(collector.recordRepeat(of: first.frame, elapsedSeconds: 120.0,
                                                            drawableWidth: 1920, drawableHeight: 1080))

        XCTAssertEqual(bridge.recordGPUCompletion(status: .completed,
                                                  startSeconds: 1_239.801, endSeconds: 1_239.804,
                                                  for: second.frame), .recorded)
        XCTAssertEqual(bridge.recordPresentationTime(1_239.95, for: second.presentationToken), .recorded)
        XCTAssertEqual(bridge.recordPresentationTime(1_120.1, for: repeated), .recorded)
        XCTAssertEqual(bridge.recordGPUCompletion(status: .completed,
                                                  startSeconds: 1_060.001, endSeconds: 1_060.004,
                                                  for: first.frame), .recorded)
        XCTAssertEqual(bridge.recordPresentationTime(1_060.05, for: first.presentationToken), .recorded)

        let report = try XCTUnwrap(collector.finish())
        XCTAssertTrue(report.captureEvidenceComplete)
        let lines = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        let renders = lines.filter { $0["type"] as? String == "render" }
        XCTAssertEqual(renders.compactMap { $0["gpuStartSeconds"] as? Double }, [1_060.001, 1_239.801])
        XCTAssertEqual(lines.filter { $0["type"] as? String == "repeat" }.count, 1)
        let presented = lines.filter { $0["type"] as? String == "presented" }
        XCTAssertEqual(presented.compactMap { $0["presentationToken"] as? String },
                       ["present-2", "present-3", "present-1"])
        let presentedTimes = presented.compactMap { $0["presentedAtSeconds"] as? Double }
        XCTAssertEqual(presentedTimes.count, 3)
        for (actual, expected) in zip(presentedTimes, [239.95, 120.1, 60.05]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9)
        }

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertTrue(produced.evidence["captureEvidenceComplete"] as? Bool ?? false)
    }

    func testMetalBridgeExplainsDroppedAndInvalidCallbacksAndLeavesEvidenceMissing() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let bridge = NativeFrameDiagnosticMetalBridge(collector: collector, routeStartHostTime: 2_000.0)
        let dropped = try XCTUnwrap(renderWithoutGPU(collector, routeFrameID: 51,
                                                     elapsed: 60.0, cpuStart: 2_060.0))
        let invalid = try XCTUnwrap(renderWithoutGPU(collector, routeFrameID: 52,
                                                     elapsed: 239.8, cpuStart: 2_239.8))

        XCTAssertEqual(bridge.recordGPUCompletion(status: .error, startSeconds: 0, endSeconds: 0,
                                                  for: dropped.frame), .rejected(.commandBufferFailed))
        XCTAssertEqual(bridge.recordPresentationTime(0, for: dropped.presentationToken),
                       .rejected(.drawableNotPresentedOrDropped))
        XCTAssertEqual(bridge.recordGPUCompletion(status: .completed,
                                                  startSeconds: 2_239.801, endSeconds: 2_239.804,
                                                  for: invalid.frame), .recorded)
        XCTAssertEqual(bridge.recordPresentationTime(.nan, for: invalid.presentationToken),
                       .rejected(.invalidTimestamp))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 2)
        XCTAssertEqual(report.invalidTimestamps, 1)
        XCTAssertEqual(report.droppedEvents, 1)
        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        XCTAssertFalse(produced.evidence["captureEvidenceComplete"] as? Bool ?? true)
    }

    func testCaptureSessionBindsRouteSuppliedMetadataAndFrameInputsToLedgerProducer() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                              routeStartHostTime: 5_000.0,
                                                              maximumRequests: 4)
        let first = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 41, hostTime: 5_060.0, cpuStart: 5_060.001)))
        let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.801)))
        let repeated = try XCTUnwrap(session.recordRepeatedFrame(
            first, hostMonotonicSeconds: 5_120.0,
            drawableSize: .init(width: 1920, height: 1080)))

        XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed,
                                                          startSeconds: 20.001, endSeconds: 20.004,
                                                          for: last.value.frame), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_239.95,
                                                             for: last.value.presentationToken), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_120.1, for: repeated.value), .recorded)
        XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed,
                                                          startSeconds: 10.001, endSeconds: 10.004,
                                                          for: first.value.frame), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05,
                                                             for: first.value.presentationToken), .recorded)

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertTrue(report.captureEvidenceComplete)
        let events = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        let header = try XCTUnwrap(events.first)
        XCTAssertEqual(header["evidenceScope"] as? String, "synthetic")
        XCTAssertEqual(header["routeSha256"] as? String, String(repeating: "d", count: 64))
        XCTAssertEqual(header["workloadSha256"] as? String, String(repeating: "e", count: 64))
        XCTAssertEqual(header["hardwareReportSha256"] as? String, String(repeating: "c", count: 64))
        XCTAssertEqual((header["source"] as? [String: Any])?["buildId"] as? String,
                       "synthetic-native-capture-session-v1")
        let frames = events.filter { $0["type"] as? String == "render" }
        XCTAssertEqual(frames.compactMap { $0["routeFrameId"] as? String }, ["route-41", "route-42"])
        XCTAssertEqual(frames.compactMap { $0["internalPixelSha256"] as? String },
                       [String(repeating: "1", count: 64), String(repeating: "1", count: 64)])
        XCTAssertEqual(events.filter { $0["type"] as? String == "repeat" }.count, 1)

        let produced = try runLedger(report.ledgerJSONL)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertTrue(produced.evidence["captureEvidenceComplete"] as? Bool ?? false)
        XCTAssertEqual(produced.evidence["performanceTargets"] as? String, "unverified")
    }

    func testCaptureSessionDoesNotInventMissingPixelsOrCallbacks() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                              routeStartHostTime: 7_000.0,
                                                              maximumRequests: 2)
        _ = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 77, hostTime: 7_060.0, cpuStart: 7_060.001,
            internalPixelSHA256: nil, outputPixelSHA256: nil)))
        XCTAssertTrue(session.recordSegmentBreak())

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.missingPixelDigests, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        XCTAssertEqual(report.segmentBreaks, 1)

        let produced = try runLedger(report.ledgerJSONL)
        XCTAssertEqual(produced.exitCode, 2)
        XCTAssertFalse(produced.evidence["captureEvidenceComplete"] as? Bool ?? true)
    }

    func testCaptureSessionRejectsDuplicateForeignAndLateCallbackRegistration() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                              routeStartHostTime: 8_000.0,
                                                              maximumRequests: 4)
        let frame = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 81, hostTime: 8_060.0, cpuStart: 8_060.001)))
        var installedGPU = 0
        var installedPresentations = 0
        let installGPU = { installedGPU += 1 }
        let installPresentation = { installedPresentations += 1 }

        XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: installGPU,
                                                      installPresentation: installPresentation), .registered)
        XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: installGPU,
                                                      installPresentation: installPresentation),
                       .rejected(.alreadyRegistered))

        let repeated = try XCTUnwrap(session.recordRepeatedFrame(
            frame, hostMonotonicSeconds: 8_120.0, drawableSize: .init(width: 1920, height: 1080)))
        XCTAssertEqual(session.registerPresentationCallback(for: repeated,
                                                             install: installPresentation), .registered)
        XCTAssertEqual(session.registerPresentationCallback(for: repeated,
                                                             install: installPresentation),
                       .rejected(.alreadyRegistered))

        let foreignSession = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                                     routeStartHostTime: 8_000.0,
                                                                     maximumRequests: 2)
        let foreignFrame = try XCTUnwrap(foreignSession.recordFreshFrame(sessionFrame(
            routeFrameID: 82, hostTime: 8_060.0, cpuStart: 8_060.001)))
        XCTAssertEqual(session.registerFreshCallbacks(for: foreignFrame, installGPU: installGPU,
                                                      installPresentation: installPresentation),
                       .rejected(.unacceptedReceipt))
        let foreignRepeat = try XCTUnwrap(foreignSession.recordRepeatedFrame(
            foreignFrame, hostMonotonicSeconds: 8_120.0,
            drawableSize: .init(width: 1920, height: 1080)))
        XCTAssertEqual(session.registerPresentationCallback(for: foreignRepeat,
                                                             install: installPresentation),
                       .rejected(.unacceptedReceipt))

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: installGPU,
                                                      installPresentation: installPresentation),
                       .rejected(.finalized))
        XCTAssertEqual(installedGPU, 1)
        XCTAssertEqual(installedPresentations, 2)
        XCTAssertEqual(session.postCutoffRejections, 1)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 2)
        XCTAssertFalse(report.captureEvidenceComplete)
    }

    func testCaptureSessionFinalizationTimesOutThenRetriesAfterHandlerInstallation() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                              routeStartHostTime: 9_000.0,
                                                              maximumRequests: 2)
        let frame = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 91, hostTime: 9_060.0, cpuStart: 9_060.001)))
        let installationEntered = DispatchSemaphore(value: 0)
        let allowInstallation = DispatchSemaphore(value: 0)
        let installationFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            let result = session.registerFreshCallbacks(for: frame, installGPU: {
                installationEntered.signal()
                allowInstallation.wait()
            }, installPresentation: {})
            XCTAssertEqual(result, .registered)
            installationFinished.signal()
        }
        XCTAssertEqual(installationEntered.wait(timeout: .now() + 1), .success)

        assertTimedOut(session.finish(by: .now()), activeRecords: 0, activeRegistrations: 1)
        assertTimedOut(session.finish(by: .now()), activeRecords: 0, activeRegistrations: 1,
                       "A timed-out close keeps ownership and can be retried")
        XCTAssertNil(session.recordFreshFrame(sessionFrame(
            routeFrameID: 92, hostTime: 9_070.0, cpuStart: 9_070.001)),
            "Timeout leaves admission closed")
        allowInstallation.signal()

        XCTAssertEqual(installationFinished.wait(timeout: .now() + 1), .success)
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertEqual(report.missingGPUCompletions, 1,
                       "Registration alone does not fabricate a GPU completion")
        XCTAssertEqual(report.missingPresentationCallbacks, 1,
                       "Registration alone does not fabricate a presented callback")
        guard case .alreadyFinalized = session.finish() else {
            return XCTFail("A second successful finalization must be reported")
        }
    }

    func testCallbackAdmissionTimeoutRetainsActiveRecordAndAllowsRetry() {
        let admission = NativeFrameDiagnosticCallbackAdmission(maximumRequests: 1)
        XCTAssertTrue(admission.beginRecord())

        XCTAssertEqual(admission.closeAndWait(until: .now()),
                       .timedOut(activeRecords: 1, activeRegistrations: 0))
        XCTAssertFalse(admission.beginRecord(), "Cutoff rejects new records while draining")

        admission.finishRecord()
        XCTAssertEqual(admission.closeAndWait(until: .now()), .ready)
        XCTAssertEqual(admission.closeAndWait(until: .now()), .alreadyFinalizing)
        admission.markFinalized()
        XCTAssertEqual(admission.closeAndWait(until: .now()), .alreadyFinalized)
    }

    func testConcurrentCallbackAdmissionCloseClaimsFinalizationOnce() {
        let admission = NativeFrameDiagnosticCallbackAdmission(maximumRequests: 1)
        XCTAssertTrue(admission.beginRecord())
        let firstWaiting = DispatchSemaphore(value: 0)
        let secondWaiting = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        let results = CallbackAdmissionCloseResults()

        finished.enter()
        DispatchQueue.global().async {
            results.append(admission.closeAndWait(until: .now() + .seconds(1), onWaiting: {
                firstWaiting.signal()
            }))
            finished.leave()
        }
        finished.enter()
        DispatchQueue.global().async {
            results.append(admission.closeAndWait(until: .now() + .seconds(1), onWaiting: {
                secondWaiting.signal()
            }))
            finished.leave()
        }

        XCTAssertEqual(firstWaiting.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(secondWaiting.wait(timeout: .now() + 1), .success)
        admission.finishRecord()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)

        let outcomes = results.values
        XCTAssertEqual(outcomes.filter { $0 == .ready }.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .alreadyFinalizing }.count, 1)
        admission.markFinalized()
        XCTAssertEqual(admission.closeAndWait(until: .now()), .alreadyFinalized)
    }

    func testReentrantFinishDuringHandlerInstallationTimesOutWithoutDeadlock() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(),
                                                              routeStartHostTime: 10_000.0,
                                                              maximumRequests: 2)
        let frame = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 101, hostTime: 10_060.0, cpuStart: 10_060.001)))
        var reentrantResult: NativeFrameDiagnosticCaptureSession.FinalizationResult?

        XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: {
            reentrantResult = session.finish(by: .now())
            XCTAssertNil(session.recordFreshFrame(sessionFrame(
                routeFrameID: 102, hostTime: 10_070.0, cpuStart: 10_070.001)))
        }, installPresentation: {}), .registered)
        guard case .some(.timedOut(activeRecords: 0, activeRegistrations: 1)) = reentrantResult else {
            return XCTFail("Reentrant finalization must report the outstanding registration")
        }

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
    }

    private func renderWithoutGPU(_ collector: NativeFrameDiagnosticCollector, routeFrameID: UInt64,
                                  elapsed: Double, cpuStart: Double)
        -> NativeFrameDiagnosticCollector.RenderReceipt? {
        collector.recordFreshRender(
            routeFrameID: routeFrameID, elapsedSeconds: elapsed,
            cpuStartSeconds: cpuStart, cpuEndSeconds: cpuStart + 0.004,
            internalWidth: 1280, internalHeight: 720,
            outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64))
    }

    func testDrainSignalSurvivesCallLeavingBeforeFinalizerWaits() throws {
        let gate = NativeFrameDiagnosticAdmissionGate()
        XCTAssertTrue(gate.enter())
        XCTAssertTrue(gate.closeAdmissions())

        let observedActiveCall = DispatchSemaphore(value: 0)
        let allowWait = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        let snapshot = LossSnapshotBox()
        DispatchQueue.global().async {
            snapshot.store(gate.waitForDrainAndSnapshot(onActiveCallObserved: {
                observedActiveCall.signal()
                allowWait.wait()
            }))
            completed.signal()
        }

        XCTAssertEqual(observedActiveCall.wait(timeout: .now() + 1), .success)
        gate.noteDrop(submission: true)
        gate.leave() // Signal arrives before the finalizer enters drained.wait().
        allowWait.signal()

        XCTAssertEqual(completed.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(snapshot.value, .init(events: 1, submissions: 1))
    }

    private final class LossSnapshotBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: NativeFrameDiagnosticAdmissionGate.LossSnapshot?

        var value: NativeFrameDiagnosticAdmissionGate.LossSnapshot? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func store(_ snapshot: NativeFrameDiagnosticAdmissionGate.LossSnapshot) {
            lock.lock()
            stored = snapshot
            lock.unlock()
        }
    }

    private final class CallbackAdmissionCloseResults: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [NativeFrameDiagnosticCallbackAdmission.CloseResult] = []

        var values: [NativeFrameDiagnosticCallbackAdmission.CloseResult] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func append(_ result: NativeFrameDiagnosticCallbackAdmission.CloseResult) {
            lock.lock()
            stored.append(result)
            lock.unlock()
        }
    }

    private func finalizedReport(_ result: NativeFrameDiagnosticCaptureSession.FinalizationResult,
                                 file: StaticString = #filePath, line: UInt = #line)
        -> NativeFrameDiagnosticCaptureSession.Report? {
        guard case .finalized(let report) = result else {
            XCTFail("Expected finalized report, got \(result)", file: file, line: line)
            return nil
        }
        return report
    }

    private func assertTimedOut(_ result: NativeFrameDiagnosticCaptureSession.FinalizationResult,
                                activeRecords: Int, activeRegistrations: Int,
                                _ message: String = "Expected bounded finalization timeout",
                                file: StaticString = #filePath, line: UInt = #line) {
        guard case .timedOut(let records, let registrations) = result else {
            return XCTFail("\(message); got \(result)", file: file, line: line)
        }
        XCTAssertEqual(records, activeRecords, file: file, line: line)
        XCTAssertEqual(registrations, activeRegistrations, file: file, line: line)
    }

    private func metadata() -> NativeFrameDiagnosticCollector.Metadata {
        .init(evidenceScope: .synthetic, hostProfile: .synthetic,
              source: .init(commit: String(repeating: "a", count: 40),
                            buildID: "synthetic-native-collector-v1",
                            binarySHA256: String(repeating: "b", count: 64),
                            toolchain: "synthetic-swift-toolchain"),
              hardwareReportSHA256: String(repeating: "c", count: 64),
              routeSHA256: String(repeating: "d", count: 64),
              workloadSHA256: String(repeating: "e", count: 64),
              target: .init(targetFPS: 30, outputMode: .reconstructed,
                            internalWidth: 1280, internalHeight: 720,
                            outputWidth: 1920, outputHeight: 1080))
    }

    private func sessionMetadata() -> NativeFrameDiagnosticCaptureSession.Metadata {
        .init(evidenceScope: .synthetic, hostProfile: .synthetic,
              source: .init(commit: String(repeating: "a", count: 40),
                            buildID: "synthetic-native-capture-session-v1",
                            binarySHA256: String(repeating: "b", count: 64),
                            toolchain: "synthetic-swift-toolchain"),
              hardwareReportSHA256: String(repeating: "c", count: 64),
              routeSHA256: String(repeating: "d", count: 64),
              workloadSHA256: String(repeating: "e", count: 64),
              target: .init(targetFPS: 30, outputMode: .reconstructed,
                            internalWidth: 1280, internalHeight: 720,
                            outputWidth: 1920, outputHeight: 1080))
    }

    private func sessionFrame(routeFrameID: UInt64, hostTime: Double, cpuStart: Double,
                              internalPixelSHA256: String? = String(repeating: "1", count: 64),
                              outputPixelSHA256: String? = String(repeating: "2", count: 64))
        -> NativeFrameDiagnosticCaptureSession.FrameInput {
        .init(routeFrameID: routeFrameID, hostMonotonicSeconds: hostTime,
              cpuStartSeconds: cpuStart, cpuEndSeconds: cpuStart + 0.004,
              internalSize: .init(width: 1280, height: 720),
              outputSize: .init(width: 1920, height: 1080),
              drawableSize: .init(width: 1920, height: 1080),
              internalPixelSHA256: internalPixelSHA256,
              outputPixelSHA256: outputPixelSHA256)
    }

    private func render(_ collector: NativeFrameDiagnosticCollector, routeFrameID: UInt64,
                        elapsed: Double, cpuStart: Double, gpuStart: Double)
        -> NativeFrameDiagnosticCollector.RenderReceipt? {
        guard let receipt = collector.recordFreshRender(
            routeFrameID: routeFrameID, elapsedSeconds: elapsed,
            cpuStartSeconds: cpuStart, cpuEndSeconds: cpuStart + 0.004,
            internalWidth: 1280, internalHeight: 720,
            outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)) else { return nil }
        XCTAssertTrue(collector.recordGPUCompletion(for: receipt.frame,
                                                     startSeconds: gpuStart, endSeconds: gpuStart + 0.003))
        return receipt
    }

    private func jsonLines(_ data: Data) throws -> [[String: Any]] {
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        return try text.split(separator: "\n").map { line in
            let value = try JSONSerialization.jsonObject(with: Data(line.utf8))
            return try XCTUnwrap(value as? [String: Any])
        }
    }

    private struct LedgerProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let evidence: [String: Any]
    }

    private func runLedger(_ report: NativeFrameDiagnosticCollector.Report) throws -> LedgerProcessResult {
        try runLedger(report.ledgerJSONL)
    }

    private func runLedger(_ ledgerJSONL: Data?) throws -> LedgerProcessResult {
        let data = try XCTUnwrap(ledgerJSONL)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("aegis-native-frame-collector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = directory.appendingPathComponent("events.jsonl")
        let output = directory.appendingPathComponent("ledger")
        try data.write(to: events, options: .withoutOverwriting)

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("Scripts/produce-physical-mac-frame-ledger.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, events.path, output.path]
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardOutput = standardOutput
        process.standardError = standardError
        try process.run()
        process.waitUntilExit()
        let stdout = String(decoding: standardOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: standardError.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let evidenceData = try Data(contentsOf: output.appendingPathComponent("producer-evidence.json"))
        let decoded = try JSONSerialization.jsonObject(with: evidenceData)
        return LedgerProcessResult(exitCode: process.terminationStatus, stdout: stdout,
                                   stderr: stderr, evidence: try XCTUnwrap(decoded as? [String: Any]))
    }
}
