import AegisCore
@testable import AegisMetal
@testable import AegisPlatform
import AppKit
import CryptoKit
import Dispatch
import Foundation
import Metal
import QuartzCore
import XCTest

final class NativeFrameDiagnosticCollectorTests: XCTestCase {
    private func snapshotSession(maximumRequests: Int = 4, captureResources: Bool = false) throws -> NativeFrameDiagnosticCaptureSession {
        let base = sessionMetadata()
        return try NativeFrameDiagnosticCaptureSession(metadata: .init(
            evidenceScope: .synthetic, hostProfile: .synthetic, source: base.source,
            hardwareReportSHA256: base.hardwareReportSHA256, routeSHA256: base.routeSHA256,
            workloadSHA256: base.workloadSHA256, target: .init(targetFPS: 60, outputMode: .reconstructed,
                internalWidth: 2560, internalHeight: 1440, outputWidth: 3840, outputHeight: 2160)),
            routeStartHostTime: 1000, maximumRequests: maximumRequests, adaptive: true,
            captureResources: captureResources)
    }

    private func snapshotRequest(_ session: NativeFrameDiagnosticCaptureSession, _ id: UInt64, _ time: Double,
                                 _ tier: AdaptiveResolution.Tier, mode: AdaptiveSceneResolution.Mode = .spatial,
                                 drawable: SIMD2<Int> = SIMD2(3840, 2160))
        -> NativeFrameDiagnosticCaptureSession.SnapshotObservation? {
        session.beginSnapshot(routeFrameID: id, decision: .init(input: tier.size, output: SIMD2(3840, 2160),
            mode: mode, previousGPUTimeMS: 99), drawableSize: drawable, cpuStart: time - 0.001, requestedAt: time)
    }

    @MainActor
    func testSnapshotCaptureConfigurationAndEmptyDrain() async throws {
        let ledger = ResourceResidencyBudget(limits: try XCTUnwrap(ResourceResidencyBudgetLimits(
            maximumDecodePeakEstimatedBytes: 0, maximumStagingEstimatedBytes: 0,
            maximumResidentEstimatedBytes: 1024, maximumInFlightRetirementEstimatedBytes: 0,
            maximumTotalEstimatedBytes: 1024, maximumTotalLogicalBytes: 1024, maximumLiveLeaseCount: 1)))
        let controls = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: ledger,
            budgetMilliseconds: 16, profile: .reconstructed4K(initial: .balanced)))
        let automatic = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: ledger,
                                                          budgetMilliseconds: 16))
        let base = sessionMetadata()
        func metadata(_ width: Int) -> NativeFrameDiagnosticCaptureSession.Metadata {
            .init(evidenceScope: .physical, hostProfile: .m1Max32GB, source: base.source,
                hardwareReportSHA256: base.hardwareReportSHA256, routeSHA256: base.routeSHA256,
                workloadSHA256: base.workloadSHA256, target: .init(targetFPS: 60, outputMode: .reconstructed,
                    internalWidth: width, internalHeight: 1440, outputWidth: 3840, outputHeight: 2160))
        }
        XCTAssertThrowsError(try automatic.beginReconstructedCapture(metadata: metadata(2560), routeStartHostTime: 1))
        XCTAssertThrowsError(try controls.beginReconstructedCapture(metadata: base, routeStartHostTime: 1))
        XCTAssertThrowsError(try controls.beginReconstructedCapture(metadata: metadata(2880), routeStartHostTime: 1))
        let session = try controls.beginReconstructedCapture(metadata: metadata(2560), routeStartHostTime: 1,
                                                              maximumRequests: 4)
        XCTAssertThrowsError(try controls.beginReconstructedCapture(metadata: metadata(2560), routeStartHostTime: 1))
        XCTAssertTrue(controls.capture === session)
        XCTAssertNil(session.resourceSeries)
        let sampled = try XCTUnwrap(NativeAdaptiveScene(rendererBudget: .standard, sharedBudget: ledger,
            budgetMilliseconds: 16, profile: .reconstructed4K(initial: .quality)))
        let sampleSession = try sampled.beginReconstructedCapture(metadata: metadata(2560), routeStartHostTime: 1,
            maximumRequests: 4, captureVisualSamples: false, captureResources: true)
        XCTAssertNotNil(sampleSession.resourceSeries)
        XCTAssertNil(sampleSession.snapshotSamples)
        let empty = await sampled.finishReconstructedCapture()
        XCTAssertEqual(try XCTUnwrap(finalizedReport(XCTUnwrap(empty))).resourceWindowCovered, false)
        let result = await controls.finishReconstructedCapture()
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertEqual(report.renderedFrames, 0)
        XCTAssertNil(report.resourceWindowCovered)
        XCTAssertFalse(report.captureEvidenceComplete)
    }

    func testSnapshotResourcesFollowTierSwitchesAndWithholdIncompleteCSV() throws {
        enum Control: CaseIterable { case valid, gap, failedGPU, stale }
        for control in Control.allCases {
            // Use a full synthetic 60 Hz window for the positive case. Negative
            // controls need just one submission per second to test coverage.
            let rate = control == .valid ? 60 : 1
            let session = try snapshotSession(maximumRequests: 180 * rate, captureResources: true)
            let series = try XCTUnwrap(session.resourceSeries)
            var reads = 0
            for step in 0..<(180 * rate) {
                let second = step / rate
                if control == .gap && (90...91).contains(second) { continue }
                let host = 1060.0 + Double(step) / Double(rate)
                let tier: AdaptiveResolution.Tier = (45..<120).contains(second) ? .balanced : .quality
                let request = try XCTUnwrap(snapshotRequest(session, UInt64(step + 1), host, tier))
                series.record(request.receipt) {
                    reads += 1
                    return .init(frame: request.receipt.frame,
                        hostTime: host + (control == .stale && second == 90 ? 0.01 : 0.0005),
                        reading: .init(processBytes: second == 45 ? 900_000 : 500_000, metalBytes: second * 100,
                                       thermalState: second == 60 ? .serious : .nominal))
                }
                request.finish(committedAt: host + 0.001, handlerInstalled: true)
                request.complete(control == .failedGPU && second == 90 ? .error : .completed,
                                 start: host, end: host + 0.003, at: host + 0.004)
                XCTAssertEqual(session.bridge.recordPresentationTime(host + 0.005,
                    for: request.receipt.presentationToken), .recorded)
            }
            let report = try XCTUnwrap(finalizedReport(session.finish()))
            XCTAssertEqual(reads, control == .gap ? 178 : 180)
            XCTAssertEqual(report.resourceWindowCovered, control == .valid)
            XCTAssertEqual(report.resourceSampleCount, control == .valid ? 180 : control == .gap ? 178 : 179)
            XCTAssertFalse(report.captureEvidenceComplete, "Resource coverage cannot replace visual samples")
            let manager = FileManager.default
            let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try manager.createDirectory(at: parent, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: parent) }
            try report.writeCapture(in: parent, runName: "run-01")
            let file = parent.appendingPathComponent("run-01/resource-samples.csv")
            let binding = parent.appendingPathComponent("run-01/resource-binding.json")
            if control == .valid {
                let rows = try XCTUnwrap(report.resourceWindow?.rows)
                XCTAssertEqual(rows.map(\.routeFrameID), (0..<180).map { UInt64($0 * 60 + 1) })
                let csv = try Data(contentsOf: file)
                let events = try Data(contentsOf: parent.appendingPathComponent("run-01/capture-events.jsonl"))
                let links = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: binding)) as? [String: Any])
                func digest(_ data: Data) -> String {
                    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                }
                XCTAssertEqual(links["schemaVersion"] as? Int, 1)
                XCTAssertEqual(links["inputSha256"] as? String, digest(events))
                XCTAssertEqual(links["resourceSamplesSha256"] as? String, digest(csv))
                let frames = try XCTUnwrap(links["frames"] as? [[String: Any]])
                XCTAssertEqual(frames.count, rows.count)
                for (frame, row) in zip(frames, rows) {
                    XCTAssertEqual(frame["frameId"] as? UInt64, row.frameID)
                    XCTAssertEqual(frame["routeFrameIdSha256"] as? String, digest(Data("route-\(row.routeFrameID)".utf8)))
                }
                try verifySyntheticResourceExport(csv, export: file.deletingLastPathComponent())
                XCTAssertThrowsError(try report.writeCapture(in: parent, runName: "run-01"))
                XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path), ["run-01"])
            } else {
                XCTAssertFalse(manager.fileExists(atPath: file.path))
                XCTAssertFalse(manager.fileExists(atPath: binding.path))
            }
        }
    }

    func testSnapshotRejectsUnmeasuredCPUStart() throws {
        let session = try snapshotSession()
        let output = SIMD2(3840, 2160)
        for start in [0.0, 1061.0] {
            XCTAssertNil(session.beginSnapshot(routeFrameID: 1, decision: .init(input: SIMD2(2560, 1440),
                output: output, mode: .spatial, previousGPUTimeMS: nil), drawableSize: output,
                cpuStart: start, requestedAt: 1060))
        }
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertEqual(report.droppedSubmissions, 2)
        XCTAssertEqual(report.invalidPairs, 2)
    }

    func testSnapshotJoinsOutOfOrderCallbacksAndRequiresVisualEvidence() throws {
        let session = try snapshotSession()
        XCTAssertNil(snapshotRequest(session, 0, 1059, .balanced))
        let frames = try [XCTUnwrap(snapshotRequest(session, 101, 1060, .quality)),
                          XCTUnwrap(snapshotRequest(session, 102, 1061, .quality)),
                          XCTUnwrap(snapshotRequest(session, 103, 1065, .balanced)),
                          XCTUnwrap(snapshotRequest(session, 104, 1239.9, .quality))]
        let times = [1060.0, 1061, 1065, 1239.9]
        for (index, observation) in frames.enumerated() {
            observation.finish(committedAt: times[index] + 0.001, handlerInstalled: true)
        }
        for (index, observation) in frames.enumerated().reversed() {
            XCTAssertEqual(session.bridge.recordPresentationTime(times[index] + 0.03,
                for: observation.receipt.presentationToken), .recorded)
            observation.complete(.completed, start: times[index], end: times[index] + 0.005, at: times[index] + 0.01)
        }
        XCTAssertNil(snapshotRequest(session, 105, 1241, .balanced))
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertEqual(report.callbacksReceived, 4)
        XCTAssertEqual(report.missingGPUCompletions, 0)
        XCTAssertEqual(report.invalidPairs, 0)
        XCTAssertEqual(report.droppedEvents, 0)
        XCTAssertEqual(report.missingVisualSamples, 2)
        XCTAssertFalse(report.captureEvidenceComplete)
        let ledger = try XCTUnwrap(report.ledgerJSONL)
        let rows = try jsonLines(ledger).filter { $0["type"] as? String == "render" }
        XCTAssertEqual(rows.compactMap { $0["routeFrameId"] as? String }, ["route-101", "route-102", "route-103", "route-104"])
        XCTAssertEqual(rows.compactMap { $0["transitionReason"] as? String },
                       ["initial", "reduceInternalResolution", "restoreInternalResolution"])
        XCTAssertEqual(rows.compactMap { $0["internalWidth"] as? Int }, [2560, 2560, 1920, 2560])
        XCTAssertTrue(rows.allSatisfy { $0["reconstructionMethod"] as? String == "metalfx-spatial" })
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(try XCTUnwrap(row["gpuCompletedAtRouteSeconds"] as? Double),
                           times[index] + 0.01 - 1000, accuracy: 0.000001)
        }
        let produced = try runLedger(ledger)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        XCTAssertTrue(diagnostics.contains { $0["code"] as? String == "visual_sample_missing_for_presented_tier" })
    }

    func testRetainedTierRecordsSubmissionAndInterruptsQualification() async throws {
        let session = try snapshotSession()
        let output = SIMD2(3840, 2160)
        let observation = try XCTUnwrap(session.beginSnapshot(routeFrameID: 1,
            decision: .init(input: SIMD2(2560, 1440), output: output, mode: .spatial,
                            previousGPUTimeMS: 20, rejectedReplacement: SIMD2(1920, 1080)),
            drawableSize: output, cpuStart: 1060, requestedAt: 1060))
        observation.finish(committedAt: 1060.001, handlerInstalled: true)
        observation.complete(.completed, start: 1060, end: 1060.005, at: 1060.01)
        XCTAssertEqual(session.bridge.recordPresentationTime(1060.02,
            for: observation.receipt.presentationToken), .recorded)
        let result = await session.finishAfterCallbacks(by: .now() + 1)
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertEqual(report.renderedFrames, 1)
        XCTAssertEqual(report.segmentBreaks, 1)
        XCTAssertFalse(report.captureEvidenceComplete)
    }

    func testDisplayInterruptionOnlyBreaksMeasuredWindow() async throws {
        let session = try snapshotSession()
        for time in [1059.0, 1060, 1240, 1241] {
            session.recordMeasuredInterruption(atHostTime: time)
        }
        let result = await session.finishAfterCallbacks(by: .now() + 1)
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertEqual(report.segmentBreaks, 2)
        XCTAssertFalse(report.captureEvidenceComplete)
    }

    func testSnapshotMeasuredTierAfterWarmupAndTransientResize() async throws {
        let session = try snapshotSession()
        let other = CGSize(width: 2560, height: 1440)
        session.recordReplayDrawableSize(other, atHostTime: 1059)
        XCTAssertNil(snapshotRequest(session, 1, 1059, .balanced))
        XCTAssertNil(snapshotRequest(session, 2, 1060, .balanced))
        let frame = try XCTUnwrap(snapshotRequest(session, 3, 1061, .quality))
        frame.complete(.completed, start: 1061, end: 1061.005, at: 1061.01)
        XCTAssertEqual(session.bridge.recordPresentationTime(1061.02, for: frame.receipt.presentationToken), .recorded)
        frame.finish(committedAt: 1061.001, handlerInstalled: true)
        session.recordReplayDrawableSize(other, atHostTime: 1062)
        session.recordReplayDrawableSize(CGSize(width: 3840, height: 2160), atHostTime: 1063)
        let result = await session.finishAfterCallbacks(by: .now() + 1)
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertEqual(report.segmentBreaks, 1)
        XCTAssertEqual(report.droppedSubmissions, 1)
        XCTAssertEqual(report.renderedFrames, 1)
        XCTAssertFalse(report.captureEvidenceComplete)
    }

    func testSnapshotRejectsFallbackEarlySwitchAndAbort() throws {
        let session = try snapshotSession()
        let first = try XCTUnwrap(snapshotRequest(session, 1, 1060, .quality))
        first.finish(committedAt: 1060.001, handlerInstalled: true)
        first.complete(.error, start: 0, end: 0, at: 1060.002)
        XCTAssertEqual(session.bridge.recordPresentationTime(0, for: first.receipt.presentationToken),
                       .rejected(.drawableNotPresentedOrDropped))
        XCTAssertNil(snapshotRequest(session, 2, 1064.99, .balanced))
        XCTAssertNil(snapshotRequest(session, 3, 1065, .quality, mode: .denied))
        XCTAssertNil(snapshotRequest(session, 4, 1066, .balanced, drawable: SIMD2(1280, 720)))
        let aborted = try XCTUnwrap(snapshotRequest(session, 5, 1067, .balanced))
        aborted.finish(committedAt: nil, handlerInstalled: false)
        let report = try XCTUnwrap(finalizedReport(session.finish(by: .now())))
        XCTAssertFalse(report.captureEvidenceComplete)
        // Three refusals plus the explicitly aborted reservation.
        XCTAssertEqual(report.droppedSubmissions, 4)
        XCTAssertEqual(report.renderedFrames, 1)
        XCTAssertEqual(report.callbacksReceived, 0)
        XCTAssertGreaterThan(report.missingGPUCompletions, 0)
        XCTAssertGreaterThan(report.missingPresentationCallbacks, 0)
    }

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

    func testCurrentDeviceAcceptsBoundedNativePhysicalTargetsAndEmitsV1Header() throws {
        typealias Collector = NativeFrameDiagnosticCollector
        let template = metadata()
        func candidate(_ fps: Int, _ width: Int, _ height: Int) -> Collector.Metadata {
            .init(evidenceScope: .physical, hostProfile: .currentDevice, source: template.source,
                  hardwareReportSHA256: template.hardwareReportSHA256, routeSHA256: template.routeSHA256,
                  workloadSHA256: template.workloadSHA256,
                  target: .init(targetFPS: fps, outputMode: .native, internalWidth: width, internalHeight: height,
                                outputWidth: width, outputHeight: height))
        }
        for fps in [30, 60, 120] {
            for (width, height) in [(1, 1), (1920, 1080), (3840, 2160)] {
                let collector = try Collector(metadata: candidate(fps, width, height), limits: .init(maximumRequests: 1))
                let report = try XCTUnwrap(collector.finish())
                let header = try XCTUnwrap(jsonLines(XCTUnwrap(report.ledgerJSONL)).first)
                XCTAssertEqual(header["schemaVersion"] as? Int, 1)
                XCTAssertEqual(header["hostProfile"] as? String, "current_device")
                XCTAssertEqual(header["evidenceScope"] as? String, "physical")
                XCTAssertNil(header["capturePolicy"])
            }
        }
        XCTAssertGreaterThanOrEqual(Collector.maximumPresentationRequests, 120 * 180)
    }

    func testCurrentDeviceRejectsSyntheticAdaptiveReconstructedAndOutOfRangeTargets() throws {
        typealias Collector = NativeFrameDiagnosticCollector
        let template = metadata()
        func candidate(scope: Collector.EvidenceScope = .physical, fps: Int = 60,
                       mode: Collector.OutputMode = .native, internalWidth: Int = 1920,
                       internalHeight: Int = 1080, outputWidth: Int = 1920, outputHeight: Int = 1080,
                       policy: Collector.AdaptiveCapturePolicy? = nil) -> Collector.Metadata {
            .init(evidenceScope: scope, hostProfile: .currentDevice, source: template.source,
                  hardwareReportSHA256: template.hardwareReportSHA256, routeSHA256: template.routeSHA256,
                  workloadSHA256: template.workloadSHA256,
                  target: .init(targetFPS: fps, outputMode: mode, internalWidth: internalWidth,
                                internalHeight: internalHeight, outputWidth: outputWidth, outputHeight: outputHeight),
                  adaptiveCapturePolicy: policy)
        }
        let invalid = [candidate(scope: .synthetic), candidate(fps: 59), candidate(fps: 0), candidate(fps: 121),
                       candidate(mode: .reconstructed), candidate(internalWidth: 1919),
                       candidate(internalHeight: 1079), candidate(internalWidth: 0, outputWidth: 0),
                       candidate(internalHeight: 0, outputHeight: 0),
                       candidate(internalWidth: 3841, outputWidth: 3841),
                       candidate(internalHeight: 2161, outputHeight: 2161),
                       candidate(policy: try adaptiveMetadata().adaptiveCapturePolicy)]
        for metadata in invalid {
            XCTAssertThrowsError(try Collector(metadata: metadata, limits: .init(maximumRequests: 1)))
        }
    }

    func testCurrentDevicePublicSessionPreservesFixedFrameValidation() throws {
        typealias Session = NativeFrameDiagnosticCaptureSession
        let fixture = sessionMetadata()
        let nativeTarget = Session.Target(targetFPS: 60, outputMode: .native,
                                          internalWidth: 1920, internalHeight: 1080,
                                          outputWidth: 1920, outputHeight: 1080)
        let physical = Session.Metadata(evidenceScope: .physical, hostProfile: .currentDevice,
                                        source: fixture.source, hardwareReportSHA256: fixture.hardwareReportSHA256,
                                        routeSHA256: fixture.routeSHA256, workloadSHA256: fixture.workloadSHA256,
                                        target: nativeTarget)
        let session = try Session(metadata: physical, routeStartHostTime: 5000, maximumRequests: 2)
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        let header = try XCTUnwrap(jsonLines(XCTUnwrap(report.ledgerJSONL)).first)
        XCTAssertEqual(header["hostProfile"] as? String, "current_device")
        XCTAssertEqual(header["schemaVersion"] as? Int, 1)
        XCTAssertFalse(report.captureEvidenceComplete, "An empty physical diagnostic has no capture evidence")

        let invalidTarget = Session.Target(targetFPS: 60, outputMode: .reconstructed,
                                           internalWidth: 1920, internalHeight: 1080,
                                           outputWidth: 1920, outputHeight: 1080)
        let invalid = Session.Metadata(evidenceScope: .physical, hostProfile: .currentDevice,
                                       source: fixture.source, hardwareReportSHA256: fixture.hardwareReportSHA256,
                                       routeSHA256: fixture.routeSHA256, workloadSHA256: fixture.workloadSHA256,
                                       target: invalidTarget)
        XCTAssertThrowsError(try Session(metadata: invalid, routeStartHostTime: 5000, maximumRequests: 2))

        let template = metadata()
        let collector = try NativeFrameDiagnosticCollector(metadata: .init(
            evidenceScope: .physical, hostProfile: .currentDevice, source: template.source,
            hardwareReportSHA256: template.hardwareReportSHA256, routeSHA256: template.routeSHA256,
            workloadSHA256: template.workloadSHA256,
            target: .init(targetFPS: 60, outputMode: .native, internalWidth: 1920, internalHeight: 1080,
                          outputWidth: 1920, outputHeight: 1080)), limits: .init(maximumRequests: 1))
        let changed = try XCTUnwrap(collector.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60, cpuStartSeconds: 100, cpuEndSeconds: 100.001,
            internalWidth: 1919, internalHeight: 1080, outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertTrue(collector.recordGPUCompletion(for: changed.frame, startSeconds: 20, endSeconds: 20.001))
        XCTAssertTrue(collector.recordPresented(changed.presentationToken, at: 60.05))
        let invalidFrameReport = try XCTUnwrap(collector.finish())
        XCTAssertEqual(invalidFrameReport.invalidFrameRecords, 1)
        XCTAssertFalse(invalidFrameReport.captureEvidenceComplete)
    }

    func testFixedModeDimensionFailuresKeepReceiptsAndReportAtFinalization() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let missingDimensions = try XCTUnwrap(collector.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: nil, internalHeight: 720, outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        let changedOutput = try XCTUnwrap(collector.recordFreshRender(
            routeFrameID: 2, elapsedSeconds: 61.0, cpuStartSeconds: 101.0, cpuEndSeconds: 101.004,
            internalWidth: 1280, internalHeight: 720, outputWidth: 1921, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: String(repeating: "3", count: 64),
            outputPixelSHA256: String(repeating: "4", count: 64)))

        XCTAssertTrue(collector.recordGPUCompletion(for: missingDimensions.frame,
                                                     startSeconds: 20.0, endSeconds: 20.003))
        XCTAssertTrue(collector.recordGPUCompletion(for: changedOutput.frame,
                                                     startSeconds: 21.0, endSeconds: 21.003))
        XCTAssertTrue(collector.recordPresented(missingDimensions.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(changedOutput.presentationToken, at: 61.05))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertEqual(report.renderedFrames, 2)
        XCTAssertEqual(report.callbacksReceived, 2)
        XCTAssertEqual(report.invalidFrameRecords, 2)
        XCTAssertEqual(report.invalidPresentationRecords, 0)
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertNotNil(report.ledgerJSONL)
    }

    func testAdaptiveCollectorMatchesMixedTierFixtureAndPythonProducer() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        let quality = NativeFrameDiagnosticCollector.InternalTier.quality2560x1440
        let balanced = NativeFrameDiagnosticCollector.InternalTier.balanced1920x1080
        let first = try XCTUnwrap(renderAdaptive(collector, routeFrameID: 101, elapsed: 60.0,
                                               cpuStart: 100.0, gpuStart: 20.0, tier: quality,
                                               reason: .initial, completeGPUCallback: false))
        let second = try XCTUnwrap(renderAdaptive(collector, routeFrameID: 102, elapsed: 150.0,
                                                cpuStart: 200.0, gpuStart: 30.0, tier: quality,
                                                reason: nil))
        let third = try XCTUnwrap(renderAdaptive(collector, routeFrameID: 103, elapsed: 239.8,
                                               cpuStart: 300.0, gpuStart: 40.0, tier: balanced,
                                               reason: .reduceInternalResolution))
        XCTAssertTrue(collector.recordPixelSample(
            for: first.frame, presentationToken: first.presentationToken, sampleID: "visual-quality",
            sampledAtSeconds: 60.1, internalWidth: quality.width, internalHeight: quality.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertTrue(collector.recordGPUCompletion(for: first.frame,
                                                     startSeconds: 20.0, endSeconds: 20.003,
                                                     completedAtRouteSeconds: 60.02))
        XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(second.presentationToken, at: 150.05))
        XCTAssertTrue(collector.recordPresented(third.presentationToken, at: 239.95))
        XCTAssertTrue(collector.recordPixelSample(
            for: third.frame, presentationToken: third.presentationToken, sampleID: "visual-balanced",
            sampledAtSeconds: 244.5, internalWidth: balanced.width, internalHeight: balanced.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "5", count: 64),
            outputPixelSHA256: String(repeating: "6", count: 64)))
        let repeated = try XCTUnwrap(collector.recordRepeat(of: third.frame, elapsedSeconds: 239.99,
                                                             drawableWidth: 3840, drawableHeight: 2160))
        XCTAssertTrue(collector.recordPresented(repeated, at: 239.995))

        let report = try XCTUnwrap(collector.finish())
        XCTAssertTrue(report.captureEvidenceComplete)
        let eventData = try XCTUnwrap(report.ledgerJSONL)
        let events = try jsonLines(eventData)
        XCTAssertEqual(events.first?["schemaVersion"] as? Int, 2)
        XCTAssertEqual(events.compactMap { $0["type"] as? String },
                       ["render", "render", "render", "repeat", "presented", "presented", "presented", "presented",
                        "visualSample", "visualSample", "summary"])
        let renderedEvents = events.filter { $0["type"] as? String == "render" }
        XCTAssertTrue(renderedEvents.allSatisfy {
            $0["internalPixelSha256"] is NSNull && $0["outputPixelSha256"] is NSNull
        }, "Full-rate render events must not imply pixel readback or hashing.")
        XCTAssertEqual(events.filter { $0["type"] as? String == "visualSample" }.count, 2)
        let fixture = try Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tests/Fixtures/PhysicalMacFrameLedger/synthetic-adaptive-events.jsonl"))
        let fixtureEvents = try jsonLines(fixture)
        XCTAssertEqual(events.count, fixtureEvents.count)
        for (actual, expected) in zip(events, fixtureEvents) {
            XCTAssertTrue((actual as NSDictionary).isEqual(to: expected),
                          "The shared Swift-to-Python fixture must match independent of JSON key order.")
        }

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertTrue(produced.evidence["captureEvidenceComplete"] as? Bool ?? false)
        XCTAssertEqual(produced.evidence["schemaVersion"] as? Int, 2)
        let usage = try XCTUnwrap(produced.evidence["tierUsage"] as? [String: [String: Any]])
        let qualityUsage = try XCTUnwrap(usage[quality.id])
        let balancedUsage = try XCTUnwrap(usage[balanced.id])
        XCTAssertEqual(qualityUsage["renderedFrames"] as? Int, 2)
        XCTAssertEqual(balancedUsage["renderedFrames"] as? Int, 1)
        XCTAssertEqual(balancedUsage["transitionsIntoTier"] as? Int, 1)
    }

    func testAdaptiveCollectorRejectsUndeclaredTierAndChangedOutputModeOrExtent() throws {
        let undeclared = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        XCTAssertNil(undeclared.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 2048, internalHeight: 1152, outputWidth: 3840, outputHeight: 2160,
            drawableWidth: 3840, drawableHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64), outputPixelSHA256: String(repeating: "2", count: 64),
            internalTierID: "undeclared_2048x1152", transitionReason: .initial,
            outputMode: .reconstructed, reconstructionMethod: "qualified-metalfx-v1"))

        let changedMode = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        XCTAssertNil(changedMode.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 2560, internalHeight: 1440, outputWidth: 3840, outputHeight: 2160,
            drawableWidth: 3840, drawableHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64), outputPixelSHA256: String(repeating: "2", count: 64),
            internalTierID: "quality_2560x1440", transitionReason: .initial,
            outputMode: .native, reconstructionMethod: "qualified-metalfx-v1"))

        let changedExtent = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        XCTAssertNil(changedExtent.recordFreshRender(
            routeFrameID: 1, elapsedSeconds: 60.0, cpuStartSeconds: 100.0, cpuEndSeconds: 100.004,
            internalWidth: 2560, internalHeight: 1440, outputWidth: 4000, outputHeight: 2160,
            drawableWidth: 4000, drawableHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64), outputPixelSHA256: String(repeating: "2", count: 64),
            internalTierID: "quality_2560x1440", transitionReason: .initial,
            outputMode: .reconstructed, reconstructionMethod: "qualified-metalfx-v1"))
    }

    func testAdaptiveVisualSampleRejectsRepeatPresentationTokenAndPunctuationPrefix() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        let tier = NativeFrameDiagnosticCollector.InternalTier.quality2560x1440
        let receipt = try XCTUnwrap(renderAdaptive(collector, routeFrameID: 1, elapsed: 60,
                                                  cpuStart: 100, gpuStart: 20, tier: tier,
                                                  reason: .initial))
        let repeatToken = try XCTUnwrap(collector.recordRepeat(of: receipt.frame, elapsedSeconds: 60.2,
                                                               drawableWidth: 3840, drawableHeight: 2160))
        XCTAssertTrue(collector.recordPresented(receipt.presentationToken, at: 60.05))
        XCTAssertTrue(collector.recordPresented(repeatToken, at: 60.25))

        XCTAssertFalse(collector.recordPixelSample(
            for: receipt.frame, presentationToken: repeatToken, sampleID: "visual-repeat",
            sampledAtSeconds: 60.3, internalWidth: tier.width, internalHeight: tier.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertFalse(collector.recordPixelSample(
            for: receipt.frame, presentationToken: receipt.presentationToken, sampleID: "-visual-invalid",
            sampledAtSeconds: 60.3, internalWidth: tier.width, internalHeight: tier.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertTrue(collector.recordPixelSample(
            for: receipt.frame, presentationToken: receipt.presentationToken, sampleID: "visual-valid",
            sampledAtSeconds: 60.3, internalWidth: tier.width, internalHeight: tier.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
    }

    func testAdaptiveVisualSampleRejectsForeignCaptureFrameAndExtent() throws {
        let captureID = UUID(uuidString: "00000000-0000-4000-8000-000000000093")!
        let collector = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata(captureID: captureID))
        let tier = NativeFrameDiagnosticCollector.InternalTier.quality2560x1440
        let receipt = try XCTUnwrap(renderAdaptive(collector, routeFrameID: 101, elapsed: 60,
                                                  cpuStart: 100, gpuStart: 20, tier: tier, reason: .initial))
        XCTAssertTrue(collector.recordPresented(receipt.presentationToken, at: 60.05))

        let foreignCapture = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata(captureID: UUID()))
        let foreignCaptureReceipt = try XCTUnwrap(renderAdaptive(
            foreignCapture, routeFrameID: 101, elapsed: 60,
            cpuStart: 100, gpuStart: 20, tier: tier, reason: .initial))
        XCTAssertFalse(collector.recordPixelSample(
            for: foreignCaptureReceipt.frame, presentationToken: receipt.presentationToken,
            sampleID: "visual-foreign-capture", sampledAtSeconds: 60.1,
            internalWidth: tier.width, internalHeight: tier.height, outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))

        let sameCaptureDifferentFrame = try NativeFrameDiagnosticCollector(
            metadata: adaptiveMetadata(captureID: captureID))
        let wrongFrame = try XCTUnwrap(renderAdaptive(
            sameCaptureDifferentFrame, routeFrameID: 102, elapsed: 60,
            cpuStart: 100, gpuStart: 20, tier: tier, reason: .initial))
        XCTAssertFalse(collector.recordPixelSample(
            for: wrongFrame.frame, presentationToken: receipt.presentationToken,
            sampleID: "visual-wrong-frame", sampledAtSeconds: 60.1,
            internalWidth: tier.width, internalHeight: tier.height, outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertFalse(collector.recordPixelSample(
            for: receipt.frame, presentationToken: receipt.presentationToken,
            sampleID: "visual-wrong-extent", sampledAtSeconds: 60.1,
            internalWidth: tier.width, internalHeight: tier.height, outputWidth: 4000, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertTrue(collector.recordPixelSample(
            for: receipt.frame, presentationToken: receipt.presentationToken,
            sampleID: "visual-valid-identity", sampledAtSeconds: 60.1,
            internalWidth: tier.width, internalHeight: tier.height, outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertFalse(collector.recordPixelSample(
            for: receipt.frame, presentationToken: receipt.presentationToken,
            sampleID: "visual-duplicate-frame", sampledAtSeconds: 60.2,
            internalWidth: tier.width, internalHeight: tier.height, outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
    }

    func testAdaptiveVisualSamplesStaySparseAndLateSamplesFailTheBoundedDrain() throws {
        let withinBound = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        let quality = NativeFrameDiagnosticCollector.InternalTier.quality2560x1440
        let balanced = NativeFrameDiagnosticCollector.InternalTier.balanced1920x1080
        let first = try XCTUnwrap(renderAdaptive(withinBound, routeFrameID: 101, elapsed: 60,
                                                 cpuStart: 100, gpuStart: 20, tier: quality, reason: .initial))
        let middle = try XCTUnwrap(renderAdaptive(withinBound, routeFrameID: 102, elapsed: 150,
                                                  cpuStart: 200, gpuStart: 30, tier: quality, reason: nil))
        let last = try XCTUnwrap(renderAdaptive(withinBound, routeFrameID: 103, elapsed: 239.8,
                                                cpuStart: 300, gpuStart: 40, tier: balanced,
                                                reason: .reduceInternalResolution))
        XCTAssertTrue(withinBound.recordPresented(first.presentationToken, at: 60.05))
        XCTAssertTrue(withinBound.recordPresented(middle.presentationToken, at: 150.05))
        XCTAssertTrue(withinBound.recordPresented(last.presentationToken, at: 239.95))
        XCTAssertTrue(withinBound.recordPixelSample(
            for: first.frame, presentationToken: first.presentationToken, sampleID: "visual-quality",
            sampledAtSeconds: 60.1, internalWidth: quality.width, internalHeight: quality.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertTrue(withinBound.recordPixelSample(
            for: last.frame, presentationToken: last.presentationToken, sampleID: "visual-balanced",
            sampledAtSeconds: 244.5, internalWidth: balanced.width, internalHeight: balanced.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "5", count: 64),
            outputPixelSHA256: String(repeating: "6", count: 64)))
        XCTAssertFalse(withinBound.recordPixelSample(
            for: middle.frame, presentationToken: middle.presentationToken, sampleID: "visual-extra",
            sampledAtSeconds: 150.1, internalWidth: quality.width, internalHeight: quality.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "7", count: 64),
            outputPixelSHA256: String(repeating: "8", count: 64)))
        let boundedReport = try XCTUnwrap(withinBound.finish())
        XCTAssertFalse(boundedReport.captureEvidenceComplete)
        XCTAssertEqual(boundedReport.visualSampleCount, 2)
        XCTAssertEqual(boundedReport.invalidPairs, 1)
        let boundedEvents = try jsonLines(XCTUnwrap(boundedReport.ledgerJSONL))
        XCTAssertEqual(boundedEvents.filter { $0["type"] as? String == "visualSample" }.count, 2)

        let lateCollector = try NativeFrameDiagnosticCollector(metadata: adaptiveMetadata())
        let lateFirst = try XCTUnwrap(renderAdaptive(lateCollector, routeFrameID: 201, elapsed: 60,
                                                    cpuStart: 400, gpuStart: 50, tier: quality, reason: .initial))
        let lateLast = try XCTUnwrap(renderAdaptive(lateCollector, routeFrameID: 202, elapsed: 239.8,
                                                   cpuStart: 500, gpuStart: 60, tier: balanced,
                                                   reason: .reduceInternalResolution))
        XCTAssertTrue(lateCollector.recordPresented(lateFirst.presentationToken, at: 60.05))
        XCTAssertTrue(lateCollector.recordPresented(lateLast.presentationToken, at: 239.95))
        XCTAssertTrue(lateCollector.recordPixelSample(
            for: lateFirst.frame, presentationToken: lateFirst.presentationToken, sampleID: "visual-quality",
            sampledAtSeconds: 60.1, internalWidth: quality.width, internalHeight: quality.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "1", count: 64),
            outputPixelSHA256: String(repeating: "2", count: 64)))
        XCTAssertFalse(lateCollector.recordPixelSample(
            for: lateLast.frame, presentationToken: lateLast.presentationToken, sampleID: "visual-late",
            sampledAtSeconds: 245.01, internalWidth: balanced.width, internalHeight: balanced.height,
            outputWidth: 3840, outputHeight: 2160,
            internalPixelSHA256: String(repeating: "5", count: 64),
            outputPixelSHA256: String(repeating: "6", count: 64)))
        let lateReport = try XCTUnwrap(lateCollector.finish())
        XCTAssertFalse(lateReport.captureEvidenceComplete)
        XCTAssertEqual(lateReport.missingVisualSamples, 1)
        XCTAssertEqual(lateReport.invalidPairs, 1)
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

    func testFixedPixelPairsRequireBothReadbacksFromTheSameCompletedFrame() throws {
        enum Control: CaseIterable { case matched, missing, crossed, duplicate }
        for control in Control.allCases {
            let collector = try NativeFrameDiagnosticCollector(metadata: metadata(), limits: .init(maximumRequests: 2))
            let first = try XCTUnwrap(render(collector, routeFrameID: 11, elapsed: 60,
                                            cpuStart: 100, gpuStart: 101, deferPixels: true))
            let second = try XCTUnwrap(render(collector, routeFrameID: 12, elapsed: 239.8,
                                             cpuStart: 280, gpuStart: 281, deferPixels: true))
            // Synthetic callbacks cover the same window in every case. Only the pixel join varies.
            XCTAssertTrue(collector.recordPresented(first.presentationToken, at: 60.05))
            XCTAssertTrue(collector.recordPresented(second.presentationToken, at: 239.95))
            func attach(_ source: NativeFrameDiagnosticCollector.RenderReceipt,
                        _ output: NativeFrameDiagnosticCollector.RenderReceipt) -> Bool {
                collector.recordFixedPixelPair(
                    internalSample: .init(frame: source.frame, width: 1280, height: 720,
                                          sha256: String(repeating: "1", count: 64)),
                    outputSample: .init(frame: output.frame, width: 1920, height: 1080,
                                        sha256: String(repeating: "2", count: 64)))
            }
            if control != .missing {
                XCTAssertEqual(attach(second, control == .crossed ? first : second), control != .crossed)
            }
            XCTAssertTrue(attach(first, first))
            if control == .duplicate { XCTAssertFalse(attach(first, first)) }
            let report = try XCTUnwrap(collector.finish())
            XCTAssertEqual(report.missingGPUCompletions, 0)
            XCTAssertEqual(report.missingPresentationCallbacks, 0)
            XCTAssertEqual(report.missingPixelDigests, control == .missing || control == .crossed ? 1 : 0)
            XCTAssertEqual(report.invalidPairs, control == .crossed || control == .duplicate ? 1 : 0)
            XCTAssertEqual(report.captureEvidenceComplete, control == .matched)
            let rows = try jsonLines(XCTUnwrap(report.ledgerJSONL)).filter { $0["type"] as? String == "render" }
            let row = try XCTUnwrap(rows.last)
            XCTAssertEqual(row["routeFrameId"] as? String, "route-12")
            if control == .missing || control == .crossed {
                XCTAssertTrue(row["internalPixelSha256"] is NSNull)
                XCTAssertTrue(row["outputPixelSha256"] is NSNull)
            }
        }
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

    func testMetalBridgeRejectsPresentationBeforeItsOwnRequestWithoutRejectingReorderedCallbacks() throws {
        let collector = try NativeFrameDiagnosticCollector(metadata: metadata())
        let bridge = NativeFrameDiagnosticMetalBridge(collector: collector, routeStartHostTime: 1_000)
        let first = try XCTUnwrap(render(collector, routeFrameID: 41, elapsed: 60,
                                        cpuStart: 100, gpuStart: 20))
        let last = try XCTUnwrap(render(collector, routeFrameID: 42, elapsed: 239.8,
                                       cpuStart: 200, gpuStart: 30))
        let repeated = try XCTUnwrap(collector.recordRepeat(of: first.frame, elapsedSeconds: 120,
                                                            drawableWidth: 1920, drawableHeight: 1080))

        XCTAssertEqual(bridge.recordPresentationTime(1_239.7, for: last.presentationToken),
                       .rejected(.collectorRejected))
        XCTAssertEqual(bridge.recordPresentationTime(1_239.95, for: last.presentationToken), .recorded)
        XCTAssertEqual(bridge.recordPresentationTime(1_119.9, for: repeated), .rejected(.collectorRejected))
        XCTAssertEqual(bridge.recordPresentationTime(1_060.05, for: first.presentationToken), .recorded)

        let report = try XCTUnwrap(collector.finish())
        XCTAssertEqual(report.presentationRequests, 3)
        XCTAssertEqual(report.callbacksReceived, 2)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        XCTAssertEqual(report.invalidTimestamps, 0)
        XCTAssertEqual(report.invalidPairs, 2)
        XCTAssertEqual(report.droppedEvents, 2)
        XCTAssertFalse(report.captureEvidenceComplete)
        let presented = try jsonLines(XCTUnwrap(report.ledgerJSONL)).filter { $0["type"] as? String == "presented" }
        XCTAssertEqual(presented.compactMap { $0["presentationToken"] as? String }, ["present-2", "present-1"])

        let produced = try runLedger(report)
        XCTAssertEqual(produced.exitCode, 2)
        let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
        let codes = Set(diagnostics.compactMap { $0["code"] as? String })
        XCTAssertTrue(codes.contains("missing_callbacks"))
        XCTAssertTrue(codes.contains("terminal_summary_invalidpairs_nonzero"))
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

        let manager = FileManager.default
        let parent = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: parent) }
        let run = parent.appendingPathComponent("run-01")
        let stream = run.appendingPathComponent("capture-events.jsonl")
        try report.writeCapture(in: parent, runName: "run-01")
        XCTAssertEqual(try Data(contentsOf: stream), report.ledgerJSONL)
        XCTAssertFalse(manager.fileExists(atPath: run.appendingPathComponent("route-start.json").path))
        let produced = try runLedger(events: stream, output: run.appendingPathComponent("frame-ledger"))
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertTrue(produced.evidence["captureEvidenceComplete"] as? Bool ?? false)
        XCTAssertEqual(produced.evidence["performanceTargets"] as? String, "unverified")

        typealias Failure = NativeFrameDiagnosticCaptureSession.Report.ExportFailure
        for name in ["", ".", "..", "../escape", "a/b", "a\0b", String(repeating: "a", count: 129)] {
            XCTAssertThrowsError(try report.writeCapture(in: parent, runName: name)) {
                XCTAssertEqual($0 as? Failure, .invalidDestination)
            }
        }
        let alias = parent.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: run)
        XCTAssertThrowsError(try report.writeCapture(in: alias, runName: "bad"))
        for name in ["alias", "run-01"] {
            XCTAssertThrowsError(try report.writeCapture(in: parent, runName: name)) {
                XCTAssertEqual($0 as? Failure, .alreadyExists)
            }
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path).sorted(), ["alias", "run-01"])
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: run.path).sorted(), ["capture-events.jsonl", "frame-ledger"])
        XCTAssertEqual(try Data(contentsOf: stream), report.ledgerJSONL)
        try report.writeCapture(in: parent, runName: "retry")
    }

    func testReplayClockBindsUTCToTheScheduleAndOriginalStream() throws {
        typealias Session = NativeFrameDiagnosticCaptureSession
        let utc = Date(timeIntervalSince1970: 1_800_000_000.125)
        for end in [99.0, 100.002, .infinity, Double.nan] {
            var reads = [100.0, end].makeIterator()
            XCTAssertThrowsError(try Session.ReplayStart(host: { reads.next()! }, wall: { utc }))
        }
        var times = [100.0, 100.0008].makeIterator()
        let start = try Session.ReplayStart(host: { times.next()! }, wall: { utc })
        XCTAssertEqual(start.hostTime, 100.0004, accuracy: 1e-10)
        let session = try Session(metadata: sessionMetadata(), replayStart: start, observingDirectSDRFrame: nil,
                                  samplingReplayResources: false, captureAllDirectSDRFrames: false, sample: nil)
        XCTAssertEqual(try XCTUnwrap(session.remainingReplaySeconds(atHostTime: start.hostTime)), 240)
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertFalse(report.captureEvidenceComplete)
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        try report.writeCapture(in: parent, runName: "capture")
        let data = try Data(contentsOf: parent.appendingPathComponent("capture/route-start.json"))
        let binding = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(binding["schemaVersion"] as? Int, 1)
        XCTAssertEqual(binding["capturedAtUTC"] as? String, "2027-01-15T08:00:00.125Z")
        let events = try Data(contentsOf: parent.appendingPathComponent("capture/capture-events.jsonl"))
        XCTAssertEqual(binding["inputSha256"] as? String, SHA256.hash(data: events).map { String(format: "%02x", $0) }.joined())
        XCTAssertThrowsError(try report.writeCapture(in: parent, runName: "capture"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), ["capture"])
    }

    func testReplayResourceWindowSamplesOncePerSecondAndFeedsExistingReporter() throws {
        // Synthetic 60 Hz clock and counters. Exercise the entire window without sleeping or
        // claiming that the synthetic receipt times represent a presented or measured frame rate.
        let origin = 5_000.0
        let session = try NativeFrameDiagnosticCaptureSession(
            metadata: sessionMetadata(targetFPS: 60), routeStartHostTime: origin,
            maximumRequests: 10_800, observingDirectSDRFrame: nil, samplingReplayResources: true)
        let series = try XCTUnwrap(session.resourceSeries)
        var reads = 0
        for step in 0..<10_800 {
            let host = origin + 60 + Double(step) / 60
            let input = sessionFrame(routeFrameID: UInt64(3_601 + step), hostTime: host, cpuStart: host,
                                     internalPixelSHA256: nil, outputPixelSHA256: nil)
            let receipt = try XCTUnwrap(session.recordFreshFrame(input))
            series.record(receipt.value) {
                reads += 1
                let offset = step / 60
                return .init(frame: receipt.value.frame, hostTime: host + 1.0 / 512,
                             reading: .init(processBytes: offset == 45 ? 900_000 : 500_000,
                                            metalBytes: offset * 100,
                                            thermalState: offset == 60 ? .serious : .nominal))
            }
            XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: host,
                                                              endSeconds: host + 0.003, for: receipt.value.frame), .recorded)
        }
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        let window = try XCTUnwrap(report.resourceWindow)
        XCTAssertEqual(reads, 180)
        XCTAssertTrue(window.covered)
        XCTAssertEqual(window.rows.count, reads)
        XCTAssertEqual(window.rows.map(\.frameID), (0..<180).map { UInt64(1 + $0 * 60) })
        XCTAssertEqual(window.rows.map(\.routeFrameID), (0..<180).map { UInt64(3_601 + $0 * 60) })
        XCTAssertEqual(window.rows.first?.metalBytes, 0)
        XCTAssertEqual(report.callbacksReceived, 0)
        XCTAssertFalse(report.captureEvidenceComplete)
        let csv = try XCTUnwrap(window.csv)
        try verifySyntheticResourceExport(csv)
        print("Synthetic replay resources submissions=\(report.renderedFrames) rows=\(reads) "
              + "reporter=accepted callbacks=\(report.callbacksReceived) complete=\(report.captureEvidenceComplete)")
    }

    func testReplayResourceWindowRejectsGapsAndUnsettledOrInvalidReadings() throws {
        enum Control: CaseIterable { case twoSeconds, gap, lateStart, earlyEnd, stale, missing, noGPU, crossed }
        let origin = 5_000.0
        for control in Control.allCases {
            let session = try NativeFrameDiagnosticCaptureSession(
                metadata: sessionMetadata(), routeStartHostTime: origin, maximumRequests: 180,
                observingDirectSDRFrame: nil, samplingReplayResources: true)
            let series = try XCTUnwrap(session.resourceSeries)
            var previous: NativeFrameDiagnosticCaptureSession.RenderReceipt?
            for offset in 0..<180 {
                if (control == .lateStart && offset == 0) || (control == .earlyEnd && offset == 179) { continue }
                if (control == .gap && (90...91).contains(offset)) || (control == .twoSeconds && offset == 90) { continue }
                let host = origin + 60.25 + Double(offset)
                let receipt = try XCTUnwrap(session.recordFreshFrame(
                    sessionFrame(routeFrameID: UInt64(offset + 1), hostTime: host, cpuStart: host)))
                let fault = offset == 90
                let source = try XCTUnwrap(fault && control == .crossed ? previous : receipt)
                series.record(receipt.value) {
                    .init(frame: source.value.frame, hostTime: host + (fault && control == .stale ? 0.01 : 0.002),
                          reading: .init(processBytes: fault && control == .missing ? nil : 1_024,
                                         metalBytes: 0, thermalState: .fair))
                }
                if !fault || control != .noGPU {
                    XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: host,
                                                                      endSeconds: host + 0.003, for: receipt.value.frame), .recorded)
                }
                previous = receipt
            }
            let report = try XCTUnwrap(finalizedReport(session.finish()))
            let window = try XCTUnwrap(report.resourceWindow)
            XCTAssertEqual(window.covered, control == .twoSeconds, "\(control)")
            XCTAssertEqual(window.csv != nil, control == .twoSeconds, "\(control)")
            XCTAssertFalse(report.captureEvidenceComplete)
        }
    }

    private func directMetadata(width: Int, height: Int) -> NativeFrameDiagnosticCaptureSession.Metadata {
        let fixture = sessionMetadata()
        return NativeFrameDiagnosticCaptureSession.Metadata(
            evidenceScope: .synthetic, hostProfile: .synthetic, source: fixture.source,
            hardwareReportSHA256: fixture.hardwareReportSHA256, routeSHA256: fixture.routeSHA256,
            workloadSHA256: fixture.workloadSHA256,
            target: .init(targetFPS: 60, outputMode: .native, internalWidth: width, internalHeight: height,
                          outputWidth: width, outputHeight: height))
    }

    @MainActor
    func testDirectSDRStreamMatchesIndependentMetalReadbacksAcrossReplay() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal required for replay readback") }
        let origin = 5_000.0
        let side = 128
        let size = NativeFrameDiagnosticCaptureSession.Dimensions(width: side, height: side)
        let metadata = directMetadata(width: side, height: side)
        XCTAssertThrowsError(try NativeFrameDiagnosticCaptureSession(
            metadata: metadata, routeStartHostTime: origin, observingDirectSDRFrame: 1, captureAllDirectSDRFrames: true))
        let capture = try NativeFrameDiagnosticCaptureSession(
            metadata: metadata, routeStartHostTime: origin, maximumRequests: 180,
            observingDirectSDRFrame: nil, captureAllDirectSDRFrames: true)
        let stream = try XCTUnwrap(capture.pixelStream)
        XCTAssertTrue(capture.requiresReadableDrawable)
        let idle = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60)
        var inputs = Array(repeating: idle, count: 14_400)
        for tick in stride(from: 3_600, to: inputs.count, by: 60) {
            let shifted = tick % 120 == 0
            inputs[tick] = .init(elapsedSeconds: 1.0 / 60, action: shifted, reset: !shifted)
        }
        let scene = try replayShadowScene().replayingForWindowProbe(inputs, capture: capture)
        let replay = NativeStreetSceneSession(scene: scene)
        let host = Application(layout: .testStreet, title: "Replay readback fixture", presentation: nil,
                               decoration: nil, pointLight: nil, explicitScene: scene)
        let renderer = try host.makeRenderer(device: device)
        let encoder = try NativeStreetPassEncoder(path: .directSDR, device: device, queue: renderer.queue)
        let plan = try XCTUnwrap(OffscreenFramePlan(width: side, height: side, maximumBufferBytes: device.maxBufferLength,
                                                   budgetBytes: 1_048_576))
        let targets = try StreetOffscreenBindings.allocate(plan: plan, device: device)
        XCTAssertEqual(plan.readbackStride, side * 4)
        var expected: [String] = []
        var routes: [String] = []
        // Advance every input. Render only one snapshot per synthetic route second, serially.
        for tick in inputs.indices {
            let input = replay.advanceFrame(liveInput: idle).frame
            guard tick >= 3_600, tick % 60 == 0 else { continue }
            let step = try XCTUnwrap(input.routeFrameID)
            XCTAssertEqual(step, UInt64(tick + 1))
            let frame = try XCTUnwrap(NativeStreetFrameAttachments(pass: targets.makeScenePass(),
                                                                    drawableTexture: targets.output, device: device))
            let command = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            let clock = origin + Double(tick) / 60
            let start = CACurrentMediaTime()
            XCTAssertEqual(encoder.encode(renderer: renderer, input: input, frame: frame, slot: 0,
                                          command: command, elapsed: nil), .scene)
            try targets.encodeReadback(command)
            _ = capture.submitReplayFrame(routeFrameID: step, cpuStartSeconds: clock, drawableSize: size,
                                          now: { clock + (CACurrentMediaTime() - start) }, register: { receipt in
                capture.registerFreshCallbacks(for: receipt, installGPU: {
                    capture.installGPUObservation(command, frame: receipt, output: targets.output)
                }, installPresentation: {})
            }, commit: {
                let time = clock + (CACurrentMediaTime() - start)
                command.commit()
                return time
            })
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            XCTAssertTrue(stream.waitForPending(until: .now() + .seconds(5)))
            var reference = Data(bytes: targets.readback.contents(), count: plan.readbackBytes)
            for index in stride(from: 0, to: reference.count, by: 4) { reference.swapAt(index, index + 2) }
            expected.append(SHA256.hash(data: reference).map { String(format: "%02x", $0) }.joined())
            routes.append("route-\(step)")
        }
        XCTAssertEqual(expected.count, 180)
        XCTAssertGreaterThan(Set(expected).count, 1)
        XCTAssertEqual(stream.retainedStagingBytes, plan.readbackBytes)
        let report = try XCTUnwrap(finalizedReport(capture.finish()))
        XCTAssertEqual(stream.retainedStagingBytes, 0)
        let window = try XCTUnwrap(report.pixelWindow)
        XCTAssertTrue(window.valid)
        XCTAssertEqual(window.attached, 180)
        XCTAssertEqual(window.bufferCount, 1)
        XCTAssertEqual(window.stagingBytes, plan.readbackBytes)
        XCTAssertEqual(window.unfinished, 0)
        XCTAssertEqual(report.missingPixelDigests, 0)
        XCTAssertEqual(report.callbacksReceived, 0)
        XCTAssertFalse(report.captureEvidenceComplete)
        let rows = try jsonLines(XCTUnwrap(report.ledgerJSONL)).filter { $0["type"] as? String == "render" }
        XCTAssertEqual(rows.compactMap { $0["routeFrameId"] as? String }, routes)
        XCTAssertEqual(rows.compactMap { $0["internalPixelSha256"] as? String }, expected)
        XCTAssertEqual(rows.compactMap { $0["outputPixelSha256"] as? String }, expected)
        print("Synthetic replay pixel stream device=\(device.name) inputs=\(inputs.count) serialFrames=\(rows.count) "
              + "size=\(side)x\(side) distinct=\(Set(expected).count) attached=\(window.attached) "
              + "buffers=\(window.bufferCount) stagingBytes=\(window.stagingBytes) callbacks=\(report.callbacksReceived) "
              + "complete=\(report.captureEvidenceComplete)")
    }

    func testDirectSDRStreamPreservesBusySlotsRejectsCrossedCompletionAndRecovers() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal required for replay readback") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let width = 33, height = 4
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let origin = 5_000.0
        let capture = try NativeFrameDiagnosticCaptureSession(
            metadata: directMetadata(width: width, height: height), routeStartHostTime: origin, maximumRequests: 6,
            observingDirectSDRFrame: nil, captureAllDirectSDRFrames: true)
        let stream = try XCTUnwrap(capture.pixelStream)
        let size = NativeFrameDiagnosticCaptureSession.Dimensions(width: width, height: height)
        typealias Submission = (command: any MTLCommandBuffer, receipt: NativeFrameDiagnosticCaptureSession.RenderReceipt)
        func prepare(_ step: Int, in session: NativeFrameDiagnosticCaptureSession,
                     crossed: NativeFrameDiagnosticCollector.FrameIdentity? = nil) throws -> Submission {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = step.isMultiple(of: 2) ? MTLClearColorMake(0, 0, 1, 1)
                                                                        : MTLClearColorMake(1, 0, 0, 1)
            pass.colorAttachments[0].storeAction = .store
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.endEncoding()
            let host = origin + 60 + Double(step)
            let receipt = try XCTUnwrap(session.admitFreshFrame(
                routeFrameID: UInt64(100 + step), hostMonotonicSeconds: host, cpuStartSeconds: host,
                internalSize: size, outputSize: size, drawableSize: size, internalPixelSHA256: nil, outputPixelSHA256: nil))
            XCTAssertEqual(session.registerFreshCallbacks(for: receipt, installGPU: {
                if let crossed, let stream = session.pixelStream {
                    guard let ticket = stream.stage(frame: receipt.value.frame, output: texture, command: command)
                    else { return XCTFail("Expected a reusable slot") }
                    session.bridge.observeGPUCompletion(of: command, for: receipt.value.frame) { outcome in
                        stream.complete(ticket, for: crossed, outcome: outcome)
                    }
                } else {
                    session.installGPUObservation(command, frame: receipt, output: texture)
                }
            }, installPresentation: {}), .registered)
            return (command, receipt)
        }
        func submit(_ item: Submission) {
            item.command.commit()
            item.command.waitUntilCompleted()
            XCTAssertEqual(item.command.status, .completed)
            // Deliberately settle this synthetic CPU receipt after the real GPU callback.
            let end = origin + item.receipt.value.elapsedSeconds + 0.001
            XCTAssertTrue(capture.resolveFreshFrame(item.receipt, outcome: .committed(cpuEndSeconds: end)))
        }
        // All four commands are encoded before any can finish. The fourth still renders.
        let held = try (1...4).map { try prepare($0, in: capture) }
        XCTAssertEqual(stream.retainedStagingBytes, 3 * 256 * height)
        XCTAssertFalse(stream.waitForPending(until: .now()))
        for item in held { submit(item) }
        XCTAssertTrue(stream.waitForPending(until: .now() + .seconds(5)))
        submit(try prepare(5, in: capture, crossed: held[0].receipt.value.frame))
        submit(try prepare(6, in: capture))
        let report = try XCTUnwrap(finalizedReport(capture.finish(by: .now() + .seconds(5))))
        XCTAssertEqual(stream.retainedStagingBytes, 0)
        let window = try XCTUnwrap(report.pixelWindow)
        XCTAssertFalse(window.valid)
        XCTAssertEqual(window.requested, 6)
        XCTAssertEqual(window.attached, 4)
        XCTAssertEqual(window.peakPending, 3)
        XCTAssertEqual(window.capacityMisses, 1)
        XCTAssertEqual(window.bufferCount, 3)
        XCTAssertEqual(window.stagingBytes, 3 * 256 * height)
        XCTAssertEqual(window.unfinished, 0)
        XCTAssertEqual(report.missingPixelDigests, 2)
        XCTAssertEqual(report.missingGPUCompletions, 0)
        XCTAssertFalse(report.captureEvidenceComplete)
        let rows = try jsonLines(XCTUnwrap(report.ledgerJSONL)).filter { $0["type"] as? String == "render" }
        XCTAssertEqual(rows.count, 6)
        for (index, row) in rows.enumerated() {
            if index == 3 || index == 4 {
                XCTAssertTrue(row["internalPixelSha256"] is NSNull)
                XCTAssertTrue(row["outputPixelSha256"] is NSNull)
            } else {
                let rgba: [UInt8] = index.isMultiple(of: 2) ? [255, 0, 0, 255] : [0, 0, 255, 255]
                let expected = SHA256.hash(data: Data(Array(repeating: rgba, count: width * height).joined()))
                    .map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(row["internalPixelSha256"] as? String, expected)
                XCTAssertEqual(row["outputPixelSha256"] as? String, expected)
            }
        }
        // Select a non-stride-aligned image. The wrong route step must not
        // acquire evidence even when the ordinal and GPU digest are valid.
        typealias Session = NativeFrameDiagnosticCaptureSession
        XCTAssertThrowsError(try Session(metadata: directMetadata(width: width, height: height),
            routeStartHostTime: origin, observingDirectSDRFrame: nil, sample: .init(frameID: 1, routeFrameID: 101)))
        for id: UInt64 in [102, 101] {
            let session = try Session(metadata: directMetadata(width: width, height: height),
                routeStartHostTime: origin, maximumRequests: 1, observingDirectSDRFrame: nil,
                captureAllDirectSDRFrames: true, sample: .init(frameID: 1, routeFrameID: id))
            let item = try prepare(1, in: session)
            item.command.commit()
            item.command.waitUntilCompleted()
            XCTAssertTrue(session.resolveFreshFrame(item.receipt, outcome: .committed(cpuEndSeconds: origin + 61.001)))
            let settled = try XCTUnwrap(finalizedReport(session.finish(by: .now() + .seconds(5))))
            XCTAssertEqual(settled.pixelWindow?.attached, 1)
            XCTAssertEqual(settled.pixelWindow?.valid, id == 101)
            XCTAssertEqual(settled.visualSamples.count, id == 101 ? 1 : 0)
            XCTAssertFalse(settled.captureEvidenceComplete)
            if id == 101 {
                let pair = try XCTUnwrap(settled.visualSamples.first)
                XCTAssertEqual(pair.id, "fixed-1")
                XCTAssertEqual(pair.internalPNG, pair.outputPNG)
                let png = try XCTUnwrap(NSBitmapImageRep(data: pair.outputPNG))
                XCTAssertEqual(png.pixelsWide, width)
                XCTAssertEqual(png.pixelsHigh, height)
                XCTAssertEqual(png.colorAt(x: width - 1, y: height - 1)?.redComponent, 1)
            }
        }
        // Freeze the window with an encoded but uncommitted copy. The command owns its
        // Metal references, and its late completion must not reopen the stream.
        let interrupted = try NativeFrameDiagnosticCaptureSession(
            metadata: directMetadata(width: width, height: height), routeStartHostTime: origin, maximumRequests: 1,
            observingDirectSDRFrame: nil, captureAllDirectSDRFrames: true, sample: .init(frameID: 1, routeFrameID: 101))
        let late = try prepare(1, in: interrupted)
        let frozen = try XCTUnwrap(finalizedReport(interrupted.finish(by: .now())))
        let incomplete = try XCTUnwrap(frozen.pixelWindow)
        XCTAssertTrue(frozen.visualSamples.isEmpty)
        XCTAssertEqual(incomplete.unfinished, 1)
        XCTAssertEqual(incomplete.attached, 0)
        XCTAssertFalse(incomplete.valid)
        XCTAssertEqual(frozen.droppedSubmissions, 1)
        XCTAssertFalse(frozen.captureEvidenceComplete)
        XCTAssertEqual(interrupted.pixelStream?.retainedStagingBytes, 0)
        late.command.commit()
        late.command.waitUntilCompleted()
        XCTAssertEqual(late.command.status, .completed)
        XCTAssertGreaterThan(interrupted.postCutoffRejections, 0)
        XCTAssertEqual(interrupted.pixelStream?.retainedStagingBytes, 0)
        print("Replay pixel pressure peak=\(window.peakPending) stagingBytes=\(window.stagingBytes) "
              + "capacityMisses=\(window.capacityMisses) missing=\(report.missingPixelDigests) attached=\(window.attached) "
              + "cutoffUnfinished=\(incomplete.unfinished) retainedAfterFinish=\(stream.retainedStagingBytes)")
    }

    @MainActor
    func testReplayDirectSDRObserverJoinsOnlyTheSelectedSubmission() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal required for replay readback") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let width = 33, height = 4 // Force padding in every staging row.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                                   width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let fixture = sessionMetadata()
        let metadata = directMetadata(width: width, height: height)
        let origin = CACurrentMediaTime() - 90 // Synthetic route clock, no presentation callbacks.
        XCTAssertThrowsError(try NativeFrameDiagnosticCaptureSession(
            metadata: fixture, routeStartHostTime: origin, observingDirectSDRFrame: 41))
        let foreign = try NativeFrameDiagnosticCaptureSession(metadata: metadata, routeStartHostTime: origin)
        let size = NativeFrameDiagnosticCaptureSession.Dimensions(width: width, height: height)
        let other = try XCTUnwrap(foreign.admitFreshFrame(
            routeFrameID: 41, hostMonotonicSeconds: origin + 90, cpuStartSeconds: origin + 90,
            internalSize: size, outputSize: size, drawableSize: size, internalPixelSHA256: nil, outputPixelSHA256: nil))
        enum Control: CaseIterable { case matched, absent, crossed, duplicate, stale, disabled }
        for control in Control.allCases {
            let session = try NativeFrameDiagnosticCaptureSession(
                metadata: metadata, routeStartHostTime: origin, maximumRequests: 1,
                observingDirectSDRFrame: control == .disabled ? nil : (control == .absent ? 42 : 41),
                samplingReplayResources: control == .matched || control == .absent)
            XCTAssertNil(session.pixelStream)
            XCTAssertEqual(session.requiresReadableDrawable, control != .disabled)
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1)
            pass.colorAttachments[0].storeAction = .store
            let start = CACurrentMediaTime()
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.endEncoding()
            // The stale control puts the whole CPU interval before the resource read.
            _ = session.submitReplayFrame(routeFrameID: 41, cpuStartSeconds: control == .stale ? start - 1 : start,
                                         drawableSize: size, now: { control == .stale ? start - 0.5 : CACurrentMediaTime() },
                                         register: { receipt in
                session.registerFreshCallbacks(for: receipt, installGPU: {
                    if control == .crossed {
                        session.replayObserver?.stage(frame: other.value.frame, output: texture, command: command)
                        session.bridge.observeGPUCompletion(of: command, for: receipt.value.frame)
                    } else {
                        session.installGPUObservation(command, frame: receipt, output: texture)
                        if control == .duplicate {
                            session.replayObserver?.stage(frame: receipt.value.frame, output: texture, command: command)
                        }
                    }
                }, installPresentation: {})
            }, commit: {
                let time = CACurrentMediaTime()
                command.commit()
                return time
            })
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            let report = try XCTUnwrap(finalizedReport(session.finish()))
            XCTAssertEqual(report.missingGPUCompletions, 0)
            XCTAssertEqual(report.callbacksReceived, 0)
            XCTAssertFalse(report.captureEvidenceComplete)
            let rows = try jsonLines(XCTUnwrap(report.ledgerJSONL))
            let row = try XCTUnwrap(rows.first { $0["type"] as? String == "render" })
            XCTAssertEqual(row["routeFrameId"] as? String, "route-41")
            if control == .matched || control == .absent {
                let window = try XCTUnwrap(report.resourceWindow)
                XCTAssertEqual(window.rows.count, 1)
                XCTAssertEqual(window.rows.first?.routeFrameID, 41)
                XCTAssertNil(window.csv, "A single GPU observation cannot cover the route window")
                if control == .matched { XCTAssertEqual(window.rows.first, report.frameResources) }
            } else {
                XCTAssertNil(report.resourceWindow)
            }
            guard control == .matched else {
                XCTAssertNil(report.frameResources, "\(control)")
                XCTAssertEqual(report.missingPixelDigests, 1, "\(control)")
                XCTAssertTrue(row["internalPixelSha256"] is NSNull)
                XCTAssertTrue(row["outputPixelSha256"] is NSNull)
                continue
            }
            let resources = try XCTUnwrap(report.frameResources)
            XCTAssertEqual(resources.frameID, row["frameId"] as? UInt64)
            XCTAssertEqual(resources.routeFrameID, 41)
            XCTAssertGreaterThan(resources.processBytes, 0)
            XCTAssertGreaterThanOrEqual(resources.metalBytes, 0)
            XCTAssertGreaterThanOrEqual(resources.elapsedSeconds, try XCTUnwrap(row["elapsedSeconds"] as? Double))
            XCTAssertLessThanOrEqual(resources.elapsedSeconds, try XCTUnwrap(row["cpuEndSeconds"] as? Double) - origin)
            let redPixel: [UInt8] = [255, 0, 0, 255]
            let red = Data(Array(repeating: redPixel, count: width * height).joined())
            let expected = SHA256.hash(data: red).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(row["internalPixelSha256"] as? String, expected)
            XCTAssertEqual(row["outputPixelSha256"] as? String, expected)
            XCTAssertEqual(report.missingPixelDigests, 0)
            print("Synthetic direct SDR device=\(device.name) frame=\(resources.frameID) route=\(resources.routeFrameID) "
                  + "sharedRGBA=\(expected) process=\(resources.processBytes) metal=\(resources.metalBytes) "
                  + "thermal=\(resources.thermalState) callbacks=\(report.callbacksReceived) complete=\(report.captureEvidenceComplete)")
        }
    }

    @MainActor
    func testNativeReplaySubmissionRegistersBeforeCommitAndRecordsEndAfterward() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        var receipt: NativeFrameDiagnosticCaptureSession.RenderReceipt?
        var order: [String] = []
        let startedAt = session.submitReplayFrame(
            routeFrameID: 41, cpuStartSeconds: 5_060, drawableSize: .init(width: 1920, height: 1080),
            now: {
                order.append("clock")
                return order.count == 1 ? 5_060.01 : 5_060.03
            }, register: { frame in
                order.append("register")
                receipt = frame
                return session.registerFreshCallbacks(for: frame, installGPU: {}, installPresentation: {})
            }, commit: {
                order.append("commit")
                guard let receipt else {
                    XCTFail("Expected capture receipt before commit")
                    return 5_060.02
                }
                XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                                  for: receipt.value.frame), .recorded)
                XCTAssertEqual(session.bridge.recordPresentationTime(5_060.1, for: receipt.value.presentationToken), .recorded)
                return 5_060.02
            })
        XCTAssertEqual(order, ["clock", "register", "commit", "clock"])
        XCTAssertEqual(startedAt, 5_060.02)

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertEqual(report.renderedFrames, 1)
        XCTAssertEqual(report.callbacksReceived, 1)
        XCTAssertEqual(report.missingPixelDigests, 1)
        XCTAssertFalse(report.captureEvidenceComplete)
        let rows = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        XCTAssertEqual(rows.first?["evidenceScope"] as? String, "synthetic")
        let render = try XCTUnwrap(rows.first { $0["type"] as? String == "render" })
        XCTAssertEqual(render["routeFrameId"] as? String, "route-41")
        XCTAssertEqual(render["cpuStartSeconds"] as? Double, 5_060)
        XCTAssertEqual(render["cpuEndSeconds"] as? Double, 5_060.03)
        XCTAssertEqual(render["internalWidth"] as? Int, 1920)
        XCTAssertEqual(render["drawableHeight"] as? Int, 1080)
    }

    @MainActor
    func testNativeReplaySubmissionStillCommitsWhenCaptureIsSkippedOrRejected() throws {
        let size = NativeFrameDiagnosticCaptureSession.Dimensions(width: 1920, height: 1080)
        let skipped = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        var commits = 0
        let steps: [UInt64?] = [nil, 41]
        for step in steps {
            var reads = 0
            _ = skipped.submitReplayFrame(routeFrameID: step, cpuStartSeconds: 5_059, drawableSize: size,
                now: {
                    reads += 1
                    return 5_059.1
                }, register: { _ in
                    XCTFail("Untagged or warmup frames must not register callbacks")
                    return .rejected(.unacceptedReceipt)
                }, commit: {
                    commits += 1
                    return 5_059.2
                })
            XCTAssertEqual(reads, step == nil ? 0 : 1)
        }
        let skippedReport = try XCTUnwrap(finalizedReport(skipped.finish()))
        XCTAssertEqual(skippedReport.presentationRequests, 0)
        XCTAssertEqual(skippedReport.droppedSubmissions, 0)

        let rejected = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        var order: [String] = []
        _ = rejected.submitReplayFrame(routeFrameID: 42, cpuStartSeconds: 5_060, drawableSize: size,
            now: {
                order.append("clock")
                return 5_060.01
            }, register: { _ in
                order.append("register")
                return .rejected(.unacceptedReceipt)
            }, commit: {
                commits += 1
                order.append("commit")
                return 5_060.02
            })
        XCTAssertEqual(order, ["clock", "register", "commit"])
        XCTAssertEqual(commits, 3)
        let rejectedReport = try XCTUnwrap(finalizedReport(rejected.finish()))
        XCTAssertNil(rejectedReport.ledgerJSONL)
        XCTAssertEqual(rejectedReport.droppedSubmissions, 1)
        XCTAssertEqual(rejectedReport.presentationRequests, 0)
        XCTAssertFalse(rejectedReport.captureEvidenceComplete)
    }

    func testCaptureSessionJoinsCallbacksBeforeReservedFrameTimingIsFinalized() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        let first = try XCTUnwrap(reserveFrame(in: session, routeFrameID: 41, hostTime: 5_060))
        XCTAssertEqual(session.registerFreshCallbacks(for: first, installGPU: {}, installPresentation: {}), .registered)
        XCTAssertEqual(session.registerFreshCallbacks(for: first, installGPU: {}, installPresentation: {}),
                       .rejected(.alreadyRegistered))
        XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                          for: first.value.frame), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05, for: first.value.presentationToken), .recorded)
        XCTAssertTrue(session.resolveFreshFrame(first, outcome: .committed(cpuEndSeconds: 5_060.02)))
        XCTAssertFalse(session.resolveFreshFrame(first, outcome: .committed(cpuEndSeconds: 5_060.03)))

        let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
        XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 30, endSeconds: 30.004,
                                                          for: last.value.frame), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_239.95, for: last.value.presentationToken), .recorded)

        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertTrue(report.captureEvidenceComplete)
        XCTAssertEqual(report.callbacksReceived, 2)
        let events = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        let frames = events.filter { $0["type"] as? String == "render" }
        XCTAssertEqual(frames.compactMap { $0["routeFrameId"] as? String }, ["route-41", "route-42"])
        let firstRender = try XCTUnwrap(frames.first)
        XCTAssertEqual(firstRender["cpuEndSeconds"] as? Double, 5_060.02)
        XCTAssertEqual(firstRender["gpuStartSeconds"] as? Double, 20)
        let presented = events.filter { $0["type"] as? String == "presented" }
        XCTAssertEqual(presented.compactMap { $0["presentationToken"] as? String }, ["present-1", "present-2"])
        let produced = try runLedger(report.ledgerJSONL)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertEqual(produced.evidence["evidenceScope"] as? String, "synthetic")
        XCTAssertEqual(produced.evidence["performanceTargets"] as? String, "unverified")
    }

    func testCaptureSessionWithholdsLedgerForAbortedOrUnresolvedReservation() throws {
        for abort in [false, true] {
            let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
            let frame = try XCTUnwrap(reserveFrame(in: session, routeFrameID: 41, hostTime: 5_060))
            XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05, for: frame.value.presentationToken), .recorded)
            if abort {
                XCTAssertTrue(session.resolveFreshFrame(frame, outcome: .aborted))
                XCTAssertFalse(session.resolveFreshFrame(frame, outcome: .committed(cpuEndSeconds: 5_060.02)))
                XCTAssertEqual(session.bridge.recordPresentationTime(5_060.06, for: frame.value.presentationToken),
                               .rejected(.collectorRejected))
            }
            let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
                routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
            XCTAssertNotEqual(frame.value.presentationToken.value, last.value.presentationToken.value)
            XCTAssertEqual(session.bridge.recordPresentationTime(5_239.95, for: last.value.presentationToken), .recorded)
            let report = try XCTUnwrap(finalizedReport(session.finish()))
            XCTAssertFalse(report.captureEvidenceComplete)
            XCTAssertFalse(report.serializationFailed)
            XCTAssertNil(report.ledgerJSONL)
            XCTAssertThrowsError(try report.writeCapture(in: FileManager.default.temporaryDirectory,
                                                          runName: UUID().uuidString)) {
                XCTAssertEqual($0 as? NativeFrameDiagnosticCaptureSession.Report.ExportFailure, .missingLedger)
            }
            XCTAssertEqual(report.renderedFrames, 1)
            XCTAssertEqual(report.presentationRequests, 1)
            XCTAssertEqual(report.callbacksReceived, 1)
            XCTAssertEqual(report.droppedSubmissions, 1)
            XCTAssertFalse(session.resolveFreshFrame(frame, outcome: .committed(cpuEndSeconds: 5_060.02)))
        }
    }

    func testCaptureSessionCommittedReservationKeepsDroppedDrawableMissing() throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        let frame = try XCTUnwrap(reserveFrame(in: session, routeFrameID: 41, hostTime: 5_060))
        XCTAssertEqual(session.bridge.recordPresentationTime(0, for: frame.value.presentationToken),
                       .rejected(.drawableNotPresentedOrDropped))
        XCTAssertTrue(session.resolveFreshFrame(frame, outcome: .committed(cpuEndSeconds: 5_060.02)))
        let report = try XCTUnwrap(finalizedReport(session.finish()))
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.presentationRequests, 1)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        let events = try jsonLines(XCTUnwrap(report.ledgerJSONL))
        XCTAssertEqual(events.compactMap { $0["type"] as? String }, ["render", "summary"])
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

    @MainActor
    func testReplayDrawDiagnosticsSeparateClockDriftFromMissingPresentations() throws {
        let start = 5_000.0
        let metadata = sessionMetadata(targetFPS: 60)
        let fixedCapture = try NativeFrameDiagnosticCaptureSession(metadata: metadata, routeStartHostTime: start)
        let irregularCapture = try NativeFrameDiagnosticCaptureSession(metadata: metadata, routeStartHostTime: start)
        let fixture = try replayWindowTestScene()
        let scene = try XCTUnwrap(NativeStreetScene(meshTable: fixture.meshTable, snapshot: fixture.snapshot) { frame, input in
            guard input.action else { return nil }
            return BoxSceneSnapshot(eye: frame.eye + [1, 0, 0], target: frame.target, boxes: frame.boxes)
        })
        let idle = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60)
        var inputs = Array(repeating: idle, count: 14_400)
        inputs[3_605] = .init(elapsedSeconds: 0, action: true)
        let fixed = try NativeStreetSceneSession(scene: scene.replayingForWindowProbe(inputs, capture: fixedCapture))
        let irregular = try NativeStreetSceneSession(scene: scene.replayingForWindowProbe(inputs, capture: irregularCapture))

        for session in [fixed, irregular] {
            for index in 0..<3_600 {
                let draw = session.advanceFrame(liveInput: idle)
                session.recordReplayDraw(atHostTime: start + (Double(index) + 0.5) / 60,
                                         submittedTaggedFrame: draw.frame.routeFrameID != nil)
            }
            XCTAssertEqual(session.replayDrawDiagnostics?.measuredDraws, 0)
            XCTAssertEqual(session.replayDrawDiagnostics?.consumedSteps, 3_600)
        }

        var fixedIDs: [UInt64] = []
        for index in 0..<7 {
            let draw = fixed.advanceFrame(liveInput: idle)
            fixedIDs.append(try XCTUnwrap(draw.frame.routeFrameID))
            fixed.recordReplayDraw(atHostTime: start + 60 + (Double(index) + 0.5) / 60, submittedTaggedFrame: true)
        }
        XCTAssertEqual(fixedIDs, [3_601, 3_602, 3_603, 3_604, 3_605, 3_606, 3_607])
        XCTAssertEqual(fixed.replayDrawDiagnostics?.maximumLeadSteps, 0)
        XCTAssertEqual(fixed.replayDrawDiagnostics?.maximumLagSteps, 0)
        XCTAssertEqual(fixed.snapshot.eye, fixture.snapshot.eye + [1, 0, 0])

        enum DrawableOutcome: Equatable { case presented, unavailable, dropped }
        // Times are in ticks from the measured-window start. Two draws share tick 1,
        // ticks 2/3/5 have no draw, and the unavailable drawable still consumes one input.
        let schedule: [(Double, DrawableOutcome)] = [
            (0.5, .presented), (1.5, .unavailable), (1.75, .presented), (4.5, .presented), (6.5, .dropped)
        ]
        var irregularIDs: [UInt64] = []
        for (tick, outcome) in schedule {
            let hostTime = start + 60 + tick / 60
            let draw = irregular.advanceFrame(liveInput: idle)
            let step = try XCTUnwrap(draw.frame.routeFrameID)
            irregularIDs.append(step)
            irregular.recordReplayDraw(atHostTime: hostTime, submittedTaggedFrame: outcome != .unavailable)
            guard outcome != .unavailable else { continue }
            let receipt = try XCTUnwrap(irregularCapture.recordFreshFrame(
                sessionFrame(routeFrameID: step, hostTime: hostTime, cpuStart: hostTime)))
            XCTAssertEqual(irregularCapture.registerFreshCallbacks(for: receipt, installGPU: {}, installPresentation: {}),
                           .registered)
            XCTAssertEqual(irregularCapture.bridge.recordGPUCompletion(status: .completed, startSeconds: 20,
                                                                       endSeconds: 20.004, for: receipt.value.frame), .recorded)
            let presentation = irregularCapture.bridge.recordPresentationTime(
                outcome == .dropped ? 0 : hostTime + 0.005, for: receipt.value.presentationToken)
            XCTAssertEqual(presentation, outcome == .dropped ? .rejected(.drawableNotPresentedOrDropped) : .recorded)
        }
        XCTAssertEqual(irregularIDs, [3_601, 3_602, 3_603, 3_604, 3_605])
        XCTAssertEqual(irregular.snapshot.eye, fixture.snapshot.eye, "The route's action remains pending")
        let timing = try XCTUnwrap(irregular.replayDrawDiagnostics)
        XCTAssertEqual(timing.measuredDraws, 5)
        XCTAssertEqual(timing.maximumLeadSteps, 1)
        XCTAssertEqual(timing.maximumLagSteps, 2)
        XCTAssertEqual(timing.drawsWithoutTaggedSubmission, 1)
        XCTAssertEqual(timing.plannedSteps, 14_400)
        XCTAssertEqual(timing.consumedSteps, 3_605)

        let report = try XCTUnwrap(finalizedReport(irregularCapture.finish()))
        XCTAssertEqual(report.acceptedSubmissions, 4)
        XCTAssertEqual(report.presentationRequests, 4)
        XCTAssertEqual(report.callbacksReceived, 3)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        XCTAssertFalse(report.captureEvidenceComplete)
        print("Synthetic 60 Hz replay draw schedule: fixed steps \(fixedIDs), irregular steps \(irregularIDs), "
              + "peakLead=\(timing.maximumLeadSteps) peakLag=\(timing.maximumLagSteps) "
              + "drawsWithoutSubmission=\(timing.drawsWithoutTaggedSubmission) "
              + "missingPresentationCallbacks=\(report.missingPresentationCallbacks).")
    }

    @MainActor
    func testReplayShadowCatchUpPreservesInputOrderWithBoundedWork() throws {
        let warmupSteps = 3_600
        let idle = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60)
        let scene = try replayShadowScene()
        var inputs = Array(repeating: idle, count: 14_400)
        inputs[warmupSteps + 3] = .init(elapsedSeconds: 0, action: true)
        inputs[warmupSteps + 4] = .init(elapsedSeconds: 0, reset: true)
        inputs[warmupSteps + 5] = .init(elapsedSeconds: 0, action: true)

        let regularTicks = (0..<15).map { Double($0) + 0.5 }
        // One extra early draw, five missed ticks, then regular draws through recovery.
        let stalledTicks = [0.5, 1.5, 1.75, 2.5, 8.5, 9.5, 10.5, 11.5, 12.5, 13.5, 14.5]
        let fixed = try runReplayShadow(scene: scene, inputs: inputs, ticks: regularTicks, catchUpLimit: nil)
        let shifted = scene.snapshot.eye + [1, 0, 0]
        XCTAssertEqual(fixed.snapshots[3...5].map(\.eye), [shifted, scene.snapshot.eye, shifted],
                       "The action-reset-action sequence must be visible in the reducer snapshots")
        for limit in [2, 4] {
            let regular = try runReplayShadow(scene: scene, inputs: inputs, ticks: regularTicks, catchUpLimit: limit)
            XCTAssertEqual(regular.snapshots, fixed.snapshots)
            XCTAssertEqual(regular.updates, Array(repeating: 1, count: 15))
            XCTAssertEqual(regular.pending, Array(repeating: 0, count: 15))
            XCTAssertEqual(regular.exhaustedDraws, 0)
        }

        let current = try runReplayShadow(scene: scene, inputs: inputs, ticks: stalledTicks, catchUpLimit: nil)
        let capTwo = try runReplayShadow(scene: scene, inputs: inputs, ticks: stalledTicks, catchUpLimit: 2)
        let capFour = try runReplayShadow(scene: scene, inputs: inputs, ticks: stalledTicks, catchUpLimit: 4)
        XCTAssertEqual(current.updates, Array(repeating: 1, count: 11))
        XCTAssertEqual(current.pending, [0, 0, 0, 0, 4, 4, 4, 4, 4, 4, 4])
        XCTAssertEqual(current.exhaustedDraws, 7)
        XCTAssertEqual(current.snapshots, Array(fixed.snapshots.prefix(11)))
        XCTAssertEqual(capTwo.updates, [1, 1, 0, 1, 2, 2, 2, 2, 2, 1, 1])
        XCTAssertEqual(capTwo.pending, [0, 0, 0, 0, 4, 3, 2, 1, 0, 0, 0])
        XCTAssertEqual(capTwo.exhaustedDraws, 4)
        XCTAssertEqual(capTwo.snapshots, fixed.snapshots)
        XCTAssertEqual(capFour.updates, [1, 1, 0, 1, 4, 3, 1, 1, 1, 1, 1])
        XCTAssertEqual(capFour.pending, [0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(capFour.exhaustedDraws, 1)
        XCTAssertEqual(capFour.snapshots, fixed.snapshots)
        for (label, result) in [("one-step", current), ("cap-two", capTwo), ("cap-four", capFour)] {
            print("Synthetic replay shadow \(label): updates=\(result.updates) pending=\(result.pending) "
                  + "exhaustedDraws=\(result.exhaustedDraws)")
        }
    }

    @MainActor
    func testReplayShadowPairedWorkRepeatsAcrossLongStalledWindow() throws {
        let scene = try replayShadowScene()
        let warmupSteps = 3_600
        let windowSteps = 1_800
        let missed = 900..<912
        let movement = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60, horizontal: 1)
        var inputs = Array(repeating: NativeStreetSceneInput(elapsedSeconds: 1.0 / 60), count: 14_400)
        inputs.replaceSubrange(warmupSteps..<(warmupSteps + windowSteps),
                               with: repeatElement(movement, count: windowSteps))
        let actionOffsets = [902, 1_794]
        for offset in actionOffsets {
            inputs[warmupSteps + offset] = .init(elapsedSeconds: 0, action: true)
            inputs[warmupSteps + offset + 1] = .init(elapsedSeconds: 0, reset: true)
            inputs[warmupSteps + offset + 2] = .init(elapsedSeconds: 0, action: true)
        }

        let allTicks = (0..<windowSteps).map { Double($0) + 0.5 }
        let stalledTicks = allTicks.indices.filter { !missed.contains($0) }.map { allTicks[$0] }
        let reference = try runReplayShadow(scene: scene, inputs: inputs, ticks: allTicks, catchUpLimit: nil)
        for offset in actionOffsets {
            let shifted = reference.snapshots[offset - 1].eye + [1, 0, 0]
            XCTAssertEqual(reference.snapshots[offset...(offset + 2)].map(\.eye),
                           [shifted, scene.snapshot.eye, scene.snapshot.eye + [1, 0, 0]])
        }

        var firstRun: [Int: ReplayShadowRun] = [:]
        let policyOrders = [[1, 2], [2, 1], [1, 2]]
        for order in policyOrders {
            for limit in order {
                let result = try runReplayShadow(scene: scene, inputs: inputs, ticks: stalledTicks,
                                                 catchUpLimit: limit == 1 ? nil : limit)
                XCTAssertTrue(result.snapshots.elementsEqual(reference.snapshots.prefix(result.snapshots.count)),
                              "Each consumed snapshot must match the same step in the fixed route")
                if let first = firstRun[limit] {
                    XCTAssertTrue(result == first, "Work and snapshots must repeat when interleaved with the other policy")
                } else {
                    firstRun[limit] = result
                }
            }
        }
        let current = try XCTUnwrap(firstRun[1])
        let capTwo = try XCTUnwrap(firstRun[2])
        let returningDraw = missed.lowerBound
        let recovery = returningDraw..<(returningDraw + missed.count)
        XCTAssertEqual(allTicks.count - stalledTicks.count, 12)
        XCTAssertEqual(current.updates, Array(repeating: 1, count: stalledTicks.count))
        XCTAssertEqual(current.pending.last, 12)
        XCTAssertEqual(current.exhaustedDraws, 888)
        XCTAssertEqual(capTwo.snapshots.count, reference.snapshots.count)
        XCTAssertEqual(Array(capTwo.updates[recovery]), Array(repeating: 2, count: 12))
        XCTAssertEqual(Array(capTwo.pending[recovery]), Array((0..<12).reversed()))
        XCTAssertEqual(capTwo.updates.filter { $0 == 2 }.count, 12)
        XCTAssertEqual(capTwo.pending.last, 0)
        XCTAssertEqual(capTwo.exhaustedDraws, 11)
        print("Synthetic replay shadow 30 s paired work: pairs=\(policyOrders.count) nominalDraws=\(allTicks.count) "
              + "simulatedDraws=\(stalledTicks.count) missedDrawSlots=\(allTicks.count - stalledTicks.count) "
              + "oneStepUpdates=\(current.updates.reduce(0, +)) capTwoUpdates=\(capTwo.updates.reduce(0, +)) "
              + "oneStepExhaustedDraws=\(current.exhaustedDraws) capTwoExhaustedDraws=\(capTwo.exhaustedDraws) "
              + "capTwoRecoveryDraws=\(recovery.count) presentations=0")
    }

    @MainActor
    func testTimedNativeReplayWaitsForRouteEndBeforeDrainingAndReportsCaptureStatus() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        enum LastPresentation { case presented, unconsumedSchedule, resizedBetweenFrames, minimizedWhilePending, dropped, pending }
        let cases: [LastPresentation] = [.presented, .unconsumedSchedule, .resizedBetweenFrames, .minimizedWhilePending, .dropped, .pending]
        let fixture = try replayWindowTestScene()

        for lastPresentation in cases {
            let capture = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
            // Valid callbacks at both ends must not certify an unplayed 240-second trace.
            let count = lastPresentation == .unconsumedSchedule ? 7_200 : 1
            let inputs = Array(repeating: NativeStreetSceneInput(elapsedSeconds: 1.0 / 60), count: count)
            let scene = try fixture.replayingForWindowProbe(inputs, capture: capture)
            XCTAssertThrowsError(try NativeStreetApp.probeWindow(layout: .testStreet, title: "Full capture fixture",
                                                                 explicitScene: scene)) { error in
                guard case .badCommand(let message)? = error as? RenderError else {
                    return XCTFail("Expected the short probe to refuse a full capture scene")
                }
                XCTAssertEqual(message, "The short window smoke cannot run a full replay capture")
            }
            let host = Application(layout: .testStreet, title: "Replay closeout fixture", presentation: nil,
                                   decoration: nil, pointLight: nil, explicitScene: scene)
            weak var renderer: StreetRenderer? = try host.startSession(device: device)
            let early = await host.finishReplayCaptureAtRouteEnd(drainTimeout: .milliseconds(0), now: { 5_003 },
                wait: { XCTAssertEqual($0, 237) }, drain: { _, _ in
                    XCTFail("An early wake must leave the capture and renderer running")
                    return nil
                })
            XCTAssertNil(early)
            XCTAssertNotNil(renderer)
            // The same 960x540-point view can move between 2x and 1x backing scale.
            // Both submitted drawables remain 1920x1080, including after the temporary change.
            let target = CGSize(width: 1920, height: 1080)
            let smaller = CGSize(width: 960, height: 540)
            capture.recordReplayDrawableSize(smaller, atHostTime: 5_010) // Setup during warm-up.
            capture.recordReplayDrawableSize(target, atHostTime: 5_059)
            let first = try XCTUnwrap(capture.recordFreshFrame(sessionFrame(
                routeFrameID: 41, hostTime: 5_060, cpuStart: 5_060)))
            capture.recordReplayDrawableSize(lastPresentation == .resizedBetweenFrames ? smaller : target,
                                             atHostTime: 5_120)
            capture.recordReplayDrawableSize(target, atHostTime: 5_121)
            let last = try XCTUnwrap(capture.recordFreshFrame(sessionFrame(
                routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
            for frame in [first, last] {
                XCTAssertEqual(capture.registerFreshCallbacks(for: frame, installGPU: {}, installPresentation: {}), .registered)
                XCTAssertEqual(capture.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                                  for: frame.value.frame), .recorded)
            }
            XCTAssertEqual(capture.bridge.recordPresentationTime(5_060.05, for: first.value.presentationToken), .recorded)

            var hostTime: Double = 5_239.875
            var loopStops = 0
            let run = NativeReplayCaptureRun {
                loopStops += 1
                XCTAssertNil(renderer, "The window loop exits after host teardown")
            }
            await run.closeWith {
                await host.finishReplayCaptureAtRouteEnd(drainTimeout: .milliseconds(0), now: { hostTime },
                    wait: { remaining in
                        XCTAssertEqual(remaining, 0.125)
                        if lastPresentation == .minimizedWhilePending {
                            host.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification))
                        }
                        hostTime += remaining
                    }) { ownedSession, deadline in
                    XCTAssertEqual(hostTime, 5_240)
                    XCTAssertTrue(ownedSession === capture)
                    XCTAssertNil(ownedSession.recordFreshFrame(sessionFrame(
                        routeFrameID: 43, hostTime: 5_239.99, cpuStart: 5_239.99)))
                    XCTAssertNotNil(renderer)
                    let duplicate = await host.finishReplayCaptureAtRouteEnd(drainTimeout: .milliseconds(0), now: { hostTime })
                    XCTAssertNil(duplicate)
                    host.stopSession()
                    XCTAssertNotNil(renderer, "A reentrant stop must leave the renderer alive during the drain")
                    switch lastPresentation {
                    case .presented, .unconsumedSchedule, .resizedBetweenFrames, .minimizedWhilePending:
                        XCTAssertEqual(ownedSession.bridge.recordPresentationTime(5_239.95, for: last.value.presentationToken),
                                       .recorded)
                    case .dropped:
                        XCTAssertEqual(ownedSession.bridge.recordPresentationTime(0, for: last.value.presentationToken),
                                       .rejected(.drawableNotPresentedOrDropped))
                    case .pending:
                        break
                    }
                    let drained = await ownedSession.finishAfterCallbacks(by: deadline)
                    XCTAssertNotNil(renderer, "The renderer must remain live until drain returns")
                    return drained
                }
            }
            XCTAssertEqual(loopStops, 1)
            switch (lastPresentation, run.result) {
            case (.presented, .complete(let report)?), (.unconsumedSchedule, .incomplete(let report)?),
                 (.resizedBetweenFrames, .incomplete(let report)?),
                 (.minimizedWhilePending, .incomplete(let report)?):
                let interrupted = lastPresentation != .presented
                XCTAssertEqual(report.captureEvidenceComplete, !interrupted)
                XCTAssertEqual(report.segmentBreaks, interrupted ? 1 : 0)
                XCTAssertEqual(report.invalidFrameRecords, 0)
                XCTAssertEqual(report.invalidPresentationRecords, 0)
                XCTAssertEqual(report.callbacksReceived, 2)
                XCTAssertEqual(report.missingPresentationCallbacks, 0)
                XCTAssertEqual(report.missingGPUCompletions, 0)
                let produced = try runLedger(report.ledgerJSONL)
                XCTAssertEqual(produced.exitCode, interrupted ? 2 : 0, produced.stderr)
                XCTAssertEqual(produced.evidence["captureEvidenceComplete"] as? Bool, !interrupted)
                let diagnostics = try XCTUnwrap(produced.evidence["diagnostics"] as? [[String: Any]])
                XCTAssertEqual(diagnostics.compactMap { $0["code"] as? String },
                               interrupted ? ["terminal_summary_segmentbreaks_nonzero"] : [])
                print("Synthetic replay closeout: \(lastPresentation) callbacks=\(report.callbacksReceived) "
                      + "breaks=\(report.segmentBreaks) ledgerExit=\(produced.exitCode)")
            case (.dropped, .incomplete(let report)?):
                XCTAssertFalse(report.captureEvidenceComplete)
                XCTAssertEqual(report.missingPresentationCallbacks, 1)
            case (.pending, .interrupted(.drainTimedOut)?):
                break
            default:
                XCTFail("Unexpected replay closeout result for \(lastPresentation)")
            }
        }
    }

    @MainActor
    func testSubmissionCrossingWarmupChecksActualAdmittedRouteID() throws {
        for step: UInt64 in [3_600, 3_601] {
            let capture = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(targetFPS: 60),
                                                                    routeStartHostTime: 5_000)
            let schedule = try XCTUnwrap(capture.makeReplayDrawDiagnostics(inputCount: 14_400))
            var registered = false
            _ = capture.submitReplayFrame(routeFrameID: step, cpuStartSeconds: 5_059.999,
                drawableSize: .init(width: 1920, height: 1080), schedule: schedule,
                now: { 5_060.001 }, register: { frame in
                    registered = true
                    return capture.registerFreshCallbacks(for: frame, installGPU: {}, installPresentation: {})
                }, commit: { 5_060.001 })
            XCTAssertTrue(registered)
            let report = try XCTUnwrap(finalizedReport(capture.finish()))
            XCTAssertEqual(report.renderedFrames, 1)
            XCTAssertEqual(report.segmentBreaks, step == 3_600 ? 1 : 0)
        }
    }

    func testFullReplayRequiresTheMeasuredInputSequence() throws {
        for rate in [30, 60, 120] {
            let count = 240 * rate
            var clean = try XCTUnwrap(NativeReplayDrawDiagnostics(routeStartHostTime: 1,
                stepsPerSecond: rate, inputCount: count))
            var skipped = clean, untagged = clean
            let missing = 120 * rate
            for step in 1...count {
                let now = 1 + (Double(step) - 0.5) / Double(rate)
                clean.recordDraw(atHostTime: now, consumedSteps: step, submittedTaggedFrame: true)
                skipped.recordDraw(atHostTime: now, consumedSteps: step == missing ? step - 1 : step,
                                   submittedTaggedFrame: true)
                untagged.recordDraw(atHostTime: now, consumedSteps: step, submittedTaggedFrame: step != missing)
                if step == count - 1 { XCTAssertFalse(clean.submittedSchedule) }
            }
            XCTAssertTrue(clean.submittedSchedule)
            // An early first admission and a late final submission preserve
            // the total frame count while shifting the entire measured route.
            let first = UInt64(60 * rate + 1)
            let last = UInt64(180 * rate)
            XCTAssertTrue(clean.accepts(frameID: 1, routeFrameID: first))
            XCTAssertTrue(clean.accepts(frameID: last, routeFrameID: UInt64(count)))
            XCTAssertFalse(clean.accepts(frameID: 1, routeFrameID: first - 1))
            XCTAssertFalse(clean.accepts(frameID: last, routeFrameID: UInt64(count - 1)))
            XCTAssertFalse(clean.accepts(frameID: .max, routeFrameID: first))
            XCTAssertEqual(clean.expectedMeasuredSteps, rate * 180)
            XCTAssertFalse(skipped.submittedSchedule)
            XCTAssertFalse(untagged.submittedSchedule)
        }
    }

    @MainActor
    func testReplayCloseoutWithoutAReportRetainsFirstCause() async {
        var stops = 0
        let run = NativeReplayCaptureRun { stops += 1 }
        await run.closeWith { nil }
        run.interrupt(.displayBindingChanged)
        guard case .interrupted(.closeoutUnavailable)? = run.result else {
            return XCTFail("Expected unavailable closeout")
        }
        XCTAssertEqual(stops, 1)
    }

    @MainActor
    func testReplayWindowOwnerKeepsInterruptionWhenCloseoutReturnsLate() async throws {
        let capture = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        let report = try XCTUnwrap(finalizedReport(capture.finish()))
        var loopStops = 0
        let run = NativeReplayCaptureRun { loopStops += 1 }
        await run.closeWith {
            run.interrupt(.windowOccluded)
            return .incomplete(report)
        }
        run.interrupt(.windowClosed)
        guard case .interrupted(.windowOccluded)? = run.result else { return XCTFail("Expected the original interruption result") }
        XCTAssertEqual(loopStops, 1)
    }

    @MainActor
    func testReplayHoldsCannotConcealRejectedRouteActionsOrResets() throws {
        let inputs = [NativeStreetSceneInput(elapsedSeconds: 0, action: true),
                      NativeStreetSceneInput(elapsedSeconds: 0, reset: true), .init(elapsedSeconds: 0)]
        for rejected in [nil, inputs[0], inputs[1]] {
            let capture = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
            let scene = try replayWindowTestScene().replayingForWindowProbe(inputs, capture: capture,
                acceptsReplayInput: { $0 != rejected })
            let replay = NativeStreetSceneSession(scene: scene)
            for step in 1...inputs.count {
                let result = replay.advanceFrame(liveInput: .init(elapsedSeconds: 0))
                XCTAssertEqual(result.frame.routeFrameID, UInt64(step))
                XCTAssertEqual(result.result, .unchanged)
            }
            let report = try XCTUnwrap(finalizedReport(capture.finish()))
            XCTAssertEqual(report.segmentBreaks, rejected == nil ? 0 : 1)
        }
    }

    @MainActor
    func testFullReplayWindowRejectsMissingInputsBeforeLaunch() throws {
        XCTAssertThrowsError(try NativeStreetApp.captureReplayWindow(
            layout: .testStreet, title: "Empty capture fixture", scene: replayWindowTestScene(), replayInputs: [],
            metadata: sessionMetadata(), frameRate: .thirty, drainTimeout: .milliseconds(1))) { error in
                guard case .badCommand(let message)? = error as? RenderError else {
                    return XCTFail("Expected capture input validation before startup")
                }
                XCTAssertEqual(message, "A replay capture requires scripted inputs")
            }
    }

    func testCaptureSessionCallbackDrainWaitsForGPUAndPresentationBeforeFinalizing() async throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        let first = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 41, hostTime: 5_060, cpuStart: 5_060)))
        let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
        for frame in [first, last] {
            XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: {}, installPresentation: {}), .registered)
        }

        XCTAssertEqual(session.bridge.recordPresentationTime(5_239.95, for: last.value.presentationToken), .recorded)
        let missingGPU = await session.finishAfterCallbacks(by: .now())
        XCTAssertNil(missingGPU)
        XCTAssertNil(session.recordFreshFrame(sessionFrame(routeFrameID: 43, hostTime: 5_239.99, cpuStart: 5_239.99)))

        for frame in [first, last] {
            XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                              for: frame.value.frame), .recorded)
        }
        let missingPresentation = await session.finishAfterCallbacks(by: .now())
        XCTAssertNil(missingPresentation)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05, for: first.value.presentationToken), .recorded)
        let result = await session.finishAfterCallbacks(by: .now())
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertTrue(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingGPUCompletions, 0)
        XCTAssertEqual(report.missingPresentationCallbacks, 0)
        let produced = try runLedger(report.ledgerJSONL)
        XCTAssertEqual(produced.exitCode, 0, produced.stderr)
        XCTAssertEqual(produced.evidence["evidenceScope"] as? String, "synthetic")
    }

    func testLateCallbacksFromInterruptedCaptureCannotSettleRestartedReplay() async throws {
        typealias Session = NativeFrameDiagnosticCaptureSession
        let metadata = sessionMetadata()
        // Reuse even the synthetic clock origin. Only capture ownership distinguishes these receipts.
        func startReplay() throws -> (Session, Session.RenderReceipt) {
            let session = try Session(metadata: metadata, routeStartHostTime: 5_000, maximumRequests: 2)
            let first = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
                routeFrameID: 41, hostTime: 5_060, cpuStart: 5_060)))
            let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
                routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
            for receipt in [first, last] {
                XCTAssertEqual(session.registerFreshCallbacks(for: receipt, installGPU: {}, installPresentation: {}),
                               .registered)
            }
            XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 10, endSeconds: 10.004,
                                                               for: first.value.frame), .recorded)
            XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05, for: first.value.presentationToken), .recorded)
            return (session, last)
        }

        let (interrupted, stale) = try startReplay()
        XCTAssertTrue(interrupted.recordSegmentBreak())
        let frozen = try XCTUnwrap(finalizedReport(interrupted.finish()))
        XCTAssertFalse(frozen.captureEvidenceComplete)
        XCTAssertEqual(frozen.segmentBreaks, 1)
        XCTAssertEqual(frozen.missingGPUCompletions, 1)
        XCTAssertEqual(frozen.missingPresentationCallbacks, 1)

        var control: Data?
        for injectLateCallbacks in [false, true] {
            let (fresh, current) = try startReplay()
            XCTAssertEqual(current.value.frame.frameID, stale.value.frame.frameID)
            XCTAssertEqual(current.value.frame.routeFrameID, stale.value.frame.routeFrameID)
            XCTAssertEqual(current.value.presentationToken.value, stale.value.presentationToken.value)
            XCTAssertNotEqual(current.value.frame, stale.value.frame)
            XCTAssertNotEqual(current.value.presentationToken, stale.value.presentationToken)

            if injectLateCallbacks {
                let registration = fresh.registerFreshCallbacks(for: stale,
                    installGPU: { XCTFail("Installed stale GPU handler") },
                    installPresentation: { XCTFail("Installed stale presentation handler") })
                XCTAssertEqual(registration, .rejected(.unacceptedReceipt))
                // Metal handlers retain their original bridge. Deliver otherwise valid times after restart.
                XCTAssertEqual(interrupted.bridge.recordGPUCompletion(status: .completed, startSeconds: 15,
                                                                       endSeconds: 15.004, for: stale.value.frame),
                               .rejected(.collectorRejected))
                XCTAssertEqual(interrupted.bridge.recordPresentationTime(5_239.9, for: stale.value.presentationToken),
                               .rejected(.collectorRejected))
                XCTAssertEqual(interrupted.postCutoffRejections, 2)
                guard case .alreadyFinalized = interrupted.finish() else { return XCTFail("Reopened old capture") }
            }

            XCTAssertEqual(fresh.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                             for: current.value.frame), .recorded)
            let pending = await fresh.finishAfterCallbacks(by: .now())
            XCTAssertNil(pending, "Only the current presentation can settle the new capture")
            XCTAssertEqual(fresh.bridge.recordPresentationTime(5_239.95, for: current.value.presentationToken), .recorded)
            let result = await fresh.finishAfterCallbacks(by: .now())
            let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
            XCTAssertTrue(report.captureEvidenceComplete)
            XCTAssertEqual(report.callbacksReceived, 2)
            XCTAssertEqual(fresh.postCutoffRejections, 0)
            let ledger = try XCTUnwrap(report.ledgerJSONL)
            if injectLateCallbacks {
                let baseline = try XCTUnwrap(control)
                XCTAssertEqual(ledger, baseline)
                let produced = try runLedger(ledger)
                XCTAssertEqual(produced.exitCode, 0, produced.stderr)
                XCTAssertEqual(produced.evidence["evidenceScope"] as? String, "synthetic")
                print("Synthetic replay restart: oldRejections=\(interrupted.postCutoffRejections) "
                      + "freshCallbacks=\(report.callbacksReceived) identicalLedger=\(ledger == baseline)")
            } else {
                control = ledger
            }
        }
        let rejected = try runLedger(frozen.ledgerJSONL)
        XCTAssertEqual(rejected.exitCode, 2)
        let diagnostics = try XCTUnwrap(rejected.evidence["diagnostics"] as? [[String: Any]])
        let codes = Set(diagnostics.compactMap { $0["code"] as? String })
        XCTAssertTrue(codes.isSuperset(of: ["terminal_summary_segmentbreaks_nonzero", "gpu_timing_missing", "missing_callbacks"]))
    }

    func testCaptureSessionCallbackDrainSettlesDroppedDrawableWithoutCompletingLedger() async throws {
        let session = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(), routeStartHostTime: 5_000)
        let first = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 41, hostTime: 5_060, cpuStart: 5_060)))
        let last = try XCTUnwrap(session.recordFreshFrame(sessionFrame(
            routeFrameID: 42, hostTime: 5_239.8, cpuStart: 5_239.8)))
        for frame in [first, last] {
            XCTAssertEqual(session.registerFreshCallbacks(for: frame, installGPU: {}, installPresentation: {}), .registered)
            XCTAssertEqual(session.bridge.recordGPUCompletion(status: .completed, startSeconds: 20, endSeconds: 20.004,
                                                              for: frame.value.frame), .recorded)
        }
        let repeated = try XCTUnwrap(session.recordRepeatedFrame(last, hostMonotonicSeconds: 5_239.97,
                                                                 drawableSize: .init(width: 1920, height: 1080)))
        XCTAssertEqual(session.registerPresentationCallback(for: repeated, install: {}), .registered)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_060.05, for: first.value.presentationToken), .recorded)
        XCTAssertEqual(session.bridge.recordPresentationTime(5_239.95, for: last.value.presentationToken), .recorded)
        let waiting = await session.finishAfterCallbacks(by: .now())
        XCTAssertNil(waiting)

        XCTAssertEqual(session.bridge.recordPresentationTime(0, for: repeated.value), .rejected(.drawableNotPresentedOrDropped))
        let result = await session.finishAfterCallbacks(by: .now())
        let report = try XCTUnwrap(finalizedReport(XCTUnwrap(result)))
        XCTAssertFalse(report.captureEvidenceComplete)
        XCTAssertEqual(report.missingPresentationCallbacks, 1)
        XCTAssertEqual(report.callbacksReceived, 2)
        let produced = try runLedger(report.ledgerJSONL)
        XCTAssertEqual(produced.exitCode, 2)
        XCTAssertFalse(produced.evidence["captureEvidenceComplete"] as? Bool ?? true)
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

    private func sessionMetadata(targetFPS: Int = 30) -> NativeFrameDiagnosticCaptureSession.Metadata {
        .init(evidenceScope: .synthetic, hostProfile: .synthetic,
              source: .init(commit: String(repeating: "a", count: 40),
                            buildID: "synthetic-native-capture-session-v1",
                            binarySHA256: String(repeating: "b", count: 64),
                            toolchain: "synthetic-swift-toolchain"),
              hardwareReportSHA256: String(repeating: "c", count: 64),
              routeSHA256: String(repeating: "d", count: 64),
              workloadSHA256: String(repeating: "e", count: 64),
              target: .init(targetFPS: targetFPS, outputMode: .reconstructed,
                            internalWidth: 1280, internalHeight: 720,
                            outputWidth: 1920, outputHeight: 1080))
    }

    private func replayWindowTestScene() throws -> NativeStreetScene {
        let meshTable = try XCTUnwrap(SceneMeshResourceTable([]))
        let box = try XCTUnwrap(BoxSceneSnapshot.Box(center: [0, 0.5, 0], size: [1, 1, 1], linearColor: [0.5, 0.5, 0.5]))
        let snapshot = try XCTUnwrap(BoxSceneSnapshot(eye: [0, 3, 8], target: [0, 0, 0], boxes: [box]))
        return try XCTUnwrap(NativeStreetScene(meshTable: meshTable, snapshot: snapshot))
    }

    private func replayShadowScene() throws -> NativeStreetScene {
        let fixture = try replayWindowTestScene()
        return try XCTUnwrap(NativeStreetScene(meshTable: fixture.meshTable, snapshot: fixture.snapshot) { frame, input in
            if input.reset { return fixture.snapshot }
            let movement = input.action ? 1 : input.horizontal * Float(input.elapsedSeconds)
            guard movement != 0 else { return nil }
            return BoxSceneSnapshot(eye: frame.eye + [movement, 0, 0], target: frame.target, boxes: frame.boxes)
        })
    }

    private struct ReplayShadowRun: Equatable {
        var snapshots: [BoxSceneSnapshot] = []
        var updates: [Int] = []
        var pending: [Int] = []
        var exhaustedDraws = 0
    }

    @MainActor
    private func runReplayShadow(scene: NativeStreetScene, inputs: [NativeStreetSceneInput], ticks: [Double],
                                 catchUpLimit: Int?) throws -> ReplayShadowRun {
        let start = 5_000.0
        let warmupSteps = 3_600
        let idle = NativeStreetSceneInput(elapsedSeconds: 1.0 / 60)
        let capture = try NativeFrameDiagnosticCaptureSession(metadata: sessionMetadata(targetFPS: 60),
                                                              routeStartHostTime: start, maximumRequests: 1)
        let replay = try scene.replayingForWindowProbe(inputs, capture: capture)
        let session = NativeStreetSceneSession(scene: replay)
        for _ in 0..<warmupSteps { _ = session.advanceFrame(liveInput: idle) }

        var result = ReplayShadowRun()
        for tick in ticks {
            let expected = Int(tick) + 1
            let due = max(0, expected - result.snapshots.count)
            let updates = catchUpLimit.map { min(due, $0) } ?? 1
            for _ in 0..<updates {
                let draw = session.advanceFrame(liveInput: idle)
                XCTAssertEqual(draw.frame.routeFrameID, UInt64(warmupSteps + result.snapshots.count + 1))
                result.snapshots.append(session.snapshot)
            }
            let pending = max(0, expected - result.snapshots.count)
            result.updates.append(updates)
            result.pending.append(pending)
            if updates == (catchUpLimit ?? 1), pending > 0 { result.exhaustedDraws += 1 }
            session.recordReplayDraw(atHostTime: start + 60 + tick / 60, submittedTaggedFrame: false)
        }
        XCTAssertEqual(session.replayDrawDiagnostics?.maximumLagSteps, result.pending.max())
        XCTAssertEqual(session.replayDrawDiagnostics?.drawsWithoutTaggedSubmission, ticks.count)
        let report = try XCTUnwrap(finalizedReport(capture.finish()))
        XCTAssertEqual(report.presentationRequests, 0)
        XCTAssertEqual(report.callbacksReceived, 0)
        return result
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

    private func reserveFrame(in session: NativeFrameDiagnosticCaptureSession, routeFrameID: UInt64, hostTime: Double)
        -> NativeFrameDiagnosticCaptureSession.RenderReceipt? {
        session.admitFreshFrame(routeFrameID: routeFrameID, hostMonotonicSeconds: hostTime, cpuStartSeconds: hostTime,
                               internalSize: .init(width: 1280, height: 720), outputSize: .init(width: 1920, height: 1080),
                               drawableSize: .init(width: 1920, height: 1080),
                               internalPixelSHA256: String(repeating: "1", count: 64),
                               outputPixelSHA256: String(repeating: "2", count: 64))
    }

    private func adaptiveMetadata(captureID: UUID = UUID(uuidString: "00000000-0000-4000-8000-000000000093")!)
        throws -> NativeFrameDiagnosticCollector.Metadata {
        .init(evidenceScope: .synthetic, hostProfile: .synthetic,
              source: .init(commit: String(repeating: "a", count: 40),
                            buildID: "synthetic-adaptive-collector-v1",
                            binarySHA256: String(repeating: "b", count: 64),
                            toolchain: "synthetic-swift-toolchain"),
              hardwareReportSHA256: String(repeating: "c", count: 64),
              routeSHA256: String(repeating: "d", count: 64),
              workloadSHA256: String(repeating: "e", count: 64),
              target: .init(targetFPS: 60, outputMode: .reconstructed,
                            internalWidth: 2560, internalHeight: 1440,
                            outputWidth: 3840, outputHeight: 2160),
              adaptiveCapturePolicy: .init(reconstructionMethod: "qualified-metalfx-v1",
                                           internalTiers: NativeFrameDiagnosticCollector.InternalTier.adaptiveM1MaxTiers,
                                           minimumTierDwellSeconds: 5,
                                           maximumTierTransitions: 36),
              captureID: captureID)
    }

    private func renderAdaptive(_ collector: NativeFrameDiagnosticCollector, routeFrameID: UInt64,
                                elapsed: Double, cpuStart: Double, gpuStart: Double,
                                tier: NativeFrameDiagnosticCollector.InternalTier,
                                reason: NativeFrameDiagnosticCollector.TierTransitionReason?,
                                completeGPUCallback: Bool = true)
        -> NativeFrameDiagnosticCollector.RenderReceipt? {
        guard let receipt = collector.recordFreshRender(
            routeFrameID: routeFrameID, elapsedSeconds: elapsed,
            cpuStartSeconds: cpuStart, cpuEndSeconds: cpuStart + 0.004,
            internalWidth: tier.width, internalHeight: tier.height,
            outputWidth: 3840, outputHeight: 2160,
            drawableWidth: 3840, drawableHeight: 2160,
            internalPixelSHA256: nil,
            outputPixelSHA256: nil,
            internalTierID: tier.id, transitionReason: reason,
            outputMode: .reconstructed, reconstructionMethod: "qualified-metalfx-v1") else { return nil }
        if completeGPUCallback {
            XCTAssertTrue(collector.recordGPUCompletion(for: receipt.frame,
                                                         startSeconds: gpuStart, endSeconds: gpuStart + 0.003,
                                                         completedAtRouteSeconds: ((elapsed + 0.02) * 1_000_000).rounded()
                                                            / 1_000_000))
        }
        return receipt
    }

    private func render(_ collector: NativeFrameDiagnosticCollector, routeFrameID: UInt64,
                        elapsed: Double, cpuStart: Double, gpuStart: Double, deferPixels: Bool = false)
        -> NativeFrameDiagnosticCollector.RenderReceipt? {
        guard let receipt = collector.recordFreshRender(
            routeFrameID: routeFrameID, elapsedSeconds: elapsed,
            cpuStartSeconds: cpuStart, cpuEndSeconds: cpuStart + 0.004,
            internalWidth: 1280, internalHeight: 720,
            outputWidth: 1920, outputHeight: 1080,
            drawableWidth: 1920, drawableHeight: 1080,
            internalPixelSHA256: deferPixels ? nil : String(repeating: "1", count: 64),
            outputPixelSHA256: deferPixels ? nil : String(repeating: "2", count: 64)) else { return nil }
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

    private func verifySyntheticResourceExport(_ csv: Data, export: URL? = nil) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("Scripts/test-report-physical-mac-captures.py")
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("aegis-resources-\(UUID().uuidString).csv")
        try csv.write(to: path, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: path) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-B", "-c", """
            import runpy, sys
            from pathlib import Path
            tests = runpy.run_path(sys.argv[1])
            if sys.argv[3]:
                tests["check_swift_resource_binding"](Path(sys.argv[3]))
            tests["check_synthetic_replay_resources"](Path(sys.argv[2]).read_bytes(), adaptive=bool(sys.argv[3]))
            """, script.path, path.path, export?.path ?? ""]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "AEGIS.SyntheticResourceReporter", code: Int(process.terminationStatus))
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
        return try runLedger(events: events, output: output)
    }

    private func runLedger(events: URL, output: URL) throws -> LedgerProcessResult {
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
