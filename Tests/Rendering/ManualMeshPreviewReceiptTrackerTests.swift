import XCTest
@testable import AegisPlatform

final class ManualMeshPreviewReceiptTrackerTests: XCTestCase {
    func testQueuedRequestsKeepTheirF5EventTimesAndOrder() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let first = try XCTUnwrap(tracker.enqueueRequest(at: 9.5))
        let second = try XCTUnwrap(tracker.enqueueRequest(at: 9.75))

        XCTAssertEqual(tracker.nextRequest, first)
        XCTAssertEqual(first.requestedAt, 9.5, accuracy: 0.0001)
        XCTAssertTrue(tracker.finishRequest(first.id))
        XCTAssertEqual(tracker.nextRequest, second)
        XCTAssertEqual(second.requestedAt, 9.75, accuracy: 0.0001)
    }

    func testReceiptSeparatesRequestStageUploadCommitAndFirstPresentation() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 10))
        XCTAssertTrue(tracker.adopt(request.id, handle: 17, stagedAt: 10.025,
                                    stageAndUploadMilliseconds: 3.5))

        let attempt = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([attempt], at: 10.04)
        guard case let .presented(receipt) = tracker.recordPresentation(for: attempt, at: 10.09) else {
            return XCTFail("A positive timestamp after commit should complete the receipt")
        }

        XCTAssertEqual(receipt.requestID, request.id)
        XCTAssertEqual(receipt.handle, 17)
        XCTAssertEqual(receipt.requestToStageMilliseconds, 25, accuracy: 0.0001)
        XCTAssertEqual(receipt.stageAndUploadMilliseconds, 3.5, accuracy: 0.0001)
        XCTAssertEqual(receipt.requestToSceneCommandCommitMilliseconds, 40, accuracy: 0.0001)
        XCTAssertEqual(receipt.requestToFirstPresentationMilliseconds, 90, accuracy: 0.0001)
        XCTAssertEqual(receipt.sceneCommandCommitToPresentationMilliseconds, 50, accuracy: 0.0001)
        XCTAssertEqual(tracker.unpresentedRevisionCount, 0)
    }

    func testNoDrawableThenDroppedDrawableAllowsTheNextPresentation() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 20))
        XCTAssertTrue(tracker.adopt(request.id, handle: 4, stagedAt: 20.01,
                                    stageAndUploadMilliseconds: 1.25))

        // No drawable means preparePresentationAttempts is not called.
        XCTAssertEqual(tracker.retainedPresentationAttemptCount, 0)
        let firstAttempt = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([firstAttempt], at: 20.03)
        XCTAssertEqual(tracker.recordPresentation(for: firstAttempt, at: 0), .ignored,
                       "A dropped drawable is not a presentation and leaves the request eligible")
        XCTAssertEqual(tracker.unpresentedRevisionCount, 1)

        let retry = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([retry], at: 20.07)
        guard case let .presented(receipt) = tracker.recordPresentation(for: retry, at: 20.08) else {
            return XCTFail("The next actual presentation should complete the receipt")
        }
        XCTAssertEqual(receipt.requestID, request.id)
    }

    func testInvalidTimestampWithoutEarlierPendingDrawableTerminatesUnavailable() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 25))
        XCTAssertTrue(tracker.adopt(request.id, handle: 5, stagedAt: 25.01,
                                    stageAndUploadMilliseconds: 0.5))
        let attempt = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([attempt], at: 25.03, earliestPresentationBound: 25.02)
        XCTAssertEqual(tracker.recordPresentation(for: attempt, at: 25.029),
                       .presentationTimingUnavailable(requestID: request.id, handle: 5),
                       "An invalid timestamp must terminate once no earlier drawable can establish a first presentation")
        XCTAssertEqual(tracker.unpresentedRevisionCount, 0)
        XCTAssertTrue(tracker.preparePresentationAttempts().attempts.isEmpty,
                      "A later timestamp cannot repair an unresolved earlier drawable")
    }

    func testInvalidTimestampWaitsForEarlierPendingDrawableThatCanProveFirstPresentation() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 25))
        XCTAssertTrue(tracker.adopt(request.id, handle: 5, stagedAt: 25.01,
                                    stageAndUploadMilliseconds: 0.5))
        let earlier = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([earlier], at: 25.03, earliestPresentationBound: 25.02)
        let later = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([later], at: 25.05, earliestPresentationBound: 25.04)

        XCTAssertEqual(tracker.recordPresentation(for: later, at: 25.049), .ignored,
                       "An earlier pending drawable may still provide a comparable first timestamp")
        guard case let .presented(receipt) = tracker.recordPresentation(for: earlier, at: 25.035) else {
            return XCTFail("A valid earlier presentation should still complete the receipt")
        }
        XCTAssertEqual(receipt.requestID, request.id)
        XCTAssertEqual(receipt.sceneCommandCommittedAt, 25.03, accuracy: 0.0001)
        XCTAssertEqual(receipt.firstPresentationAt, 25.035, accuracy: 0.0001)
    }

    func testEarliestActualPresentationTimestampWinsOverSubmissionOrder() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 26))
        XCTAssertTrue(tracker.adopt(request.id, handle: 6, stagedAt: 26.01,
                                    stageAndUploadMilliseconds: 0.75))

        let earlierSubmitted = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([earlierSubmitted], at: 26.02)
        let laterSubmitted = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([laterSubmitted], at: 26.03)

        XCTAssertEqual(tracker.recordPresentation(for: laterSubmitted, at: 26.10), .ignored,
                       "A callback cannot finish while an earlier committed drawable may have presented first")
        guard case let .presented(receipt) = tracker.recordPresentation(for: earlierSubmitted, at: 26.11) else {
            return XCTFail("Resolved timestamps should produce a first-presentation receipt")
        }
        XCTAssertEqual(receipt.requestID, request.id)
        XCTAssertEqual(receipt.sceneCommandCommittedAt, 26.03, accuracy: 0.0001)
        XCTAssertEqual(receipt.firstPresentationAt, 26.10, accuracy: 0.0001,
                       "The first actual timestamp may belong to a later-submitted drawable")
    }

    func testSubmissionStartIsUsedAsConservativeEarlierPresentationBound() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 27))
        XCTAssertTrue(tracker.adopt(request.id, handle: 7, stagedAt: 27.01,
                                    stageAndUploadMilliseconds: 0.5))

        let candidate = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([candidate], at: 27.03)
        let unresolved = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([unresolved], at: 27.11, earliestPresentationBound: 27.09)

        XCTAssertEqual(tracker.recordPresentation(for: candidate, at: 27.10), .ignored,
                       "A command whose commit call began before this timestamp could have displayed first")
        guard case let .presented(receipt) = tracker.recordPresentation(for: unresolved, at: 27.12) else {
            return XCTFail("Both actual presentation timestamps should resolve the earliest frame")
        }
        XCTAssertEqual(receipt.sceneCommandCommittedAt, 27.03, accuracy: 0.0001)
        XCTAssertEqual(receipt.firstPresentationAt, 27.10, accuracy: 0.0001)
    }

    func testLaterDrawableWaitsForEarlierDroppedCallbackAndNextRequest() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let first = try XCTUnwrap(tracker.enqueueRequest(at: 30))
        XCTAssertTrue(tracker.adopt(first.id, handle: 9, stagedAt: 30.01,
                                    stageAndUploadMilliseconds: 1))
        let failedDrawable = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([failedDrawable], at: 30.03)

        // Frame B is submitted while frame A's callback is delayed.
        let laterDrawable = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([laterDrawable], at: 30.04)
        XCTAssertEqual(tracker.recordPresentation(for: laterDrawable, at: 30.10), .ignored,
                       "A later callback waits until the earlier drawable is resolved")

        guard case let .presented(firstReceipt) = tracker.recordPresentation(for: failedDrawable, at: 0) else {
            return XCTFail("A dropped earlier drawable should allow the already-observed later drawable")
        }
        XCTAssertEqual(firstReceipt.requestID, first.id)
        XCTAssertEqual(firstReceipt.sceneCommandCommittedAt, 30.04, accuracy: 0.0001)
        XCTAssertEqual(firstReceipt.firstPresentationAt, 30.10, accuracy: 0.0001)
        XCTAssertEqual(tracker.recordPresentation(for: failedDrawable, at: 30.11), .ignored)

        let rejected = try XCTUnwrap(tracker.enqueueRequest(at: 30.12))
        XCTAssertTrue(tracker.finishRequest(rejected.id))
        let second = try XCTUnwrap(tracker.enqueueRequest(at: 30.13))
        XCTAssertTrue(tracker.adopt(second.id, handle: 9, stagedAt: 30.14,
                                    stageAndUploadMilliseconds: 2))
        let secondAttempt = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([secondAttempt], at: 30.15)
        guard case let .presented(secondReceipt) = tracker.recordPresentation(for: secondAttempt, at: 30.16) else {
            return XCTFail("A subsequent accepted revision should keep its own request ID")
        }
        XCTAssertEqual(secondReceipt.requestID, second.id)
        XCTAssertNotEqual(secondReceipt.requestID, rejected.id)
    }

    func testDroppedDrawableCanRetryBeforeObservationBudgetIsExhausted() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        let request = try XCTUnwrap(tracker.enqueueRequest(at: 40))
        XCTAssertTrue(tracker.adopt(request.id, handle: 11, stagedAt: 40.01,
                                    stageAndUploadMilliseconds: 0.5))
        let dropped = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([dropped], at: 40.02)
        XCTAssertEqual(tracker.recordPresentation(for: dropped, at: 0), .ignored)

        let retry = try XCTUnwrap(tracker.preparePresentationAttempts().attempts.first)
        tracker.commandCommitted([retry], at: 40.03)
        guard case let .presented(receipt) = tracker.recordPresentation(for: retry, at: 40.04) else {
            return XCTFail("A failed command should leave later drawable observation available")
        }
        XCTAssertEqual(receipt.requestID, request.id)
        XCTAssertEqual(receipt.sceneCommandCommittedAt, 40.03, accuracy: 0.0001)
    }

    func testRequestsRevisionsAndDrawableObservationsStayBoundedAndGapSuppressesTiming() throws {
        var tracker = ManualMeshPreviewReceiptTracker()
        var queued: [ManualMeshPreviewReceiptTracker.Request] = []
        for offset in 0..<ManualMeshPreviewReceiptTracker.maximumPendingRequests {
            queued.append(try XCTUnwrap(tracker.enqueueRequest(at: Double(offset))))
        }
        XCTAssertNil(tracker.enqueueRequest(at: 10))
        XCTAssertEqual(tracker.pendingRequestCount, ManualMeshPreviewReceiptTracker.maximumPendingRequests)
        for request in queued { XCTAssertTrue(tracker.finishRequest(request.id)) }

        for handle in 0..<ManualMeshPreviewReceiptTracker.maximumUnpresentedRevisions {
            let requestedAt = 20 + Double(handle)
            let accepted = try XCTUnwrap(tracker.enqueueRequest(at: requestedAt))
            XCTAssertTrue(tracker.adopt(accepted.id, handle: UInt16(handle), stagedAt: requestedAt + 0.01,
                                        stageAndUploadMilliseconds: 0))
        }
        let untracked = try XCTUnwrap(tracker.enqueueRequest(at: 29))
        XCTAssertFalse(tracker.adopt(untracked.id, handle: 99, stagedAt: 29.01,
                                     stageAndUploadMilliseconds: 0))
        XCTAssertEqual(tracker.unpresentedRevisionCount,
                       ManualMeshPreviewReceiptTracker.maximumUnpresentedRevisions)

        let firstFrame = tracker.preparePresentationAttempts()
        XCTAssertEqual(firstFrame.attempts.count, ManualMeshPreviewReceiptTracker.maximumPresentationCallbacks)
        tracker.commandCommitted(firstFrame.attempts, at: 30.001)
        XCTAssertEqual(tracker.retainedPresentationAttemptCount,
                       ManualMeshPreviewReceiptTracker.maximumPresentationCallbacks)
        let secondFrame = tracker.preparePresentationAttempts()
        XCTAssertTrue(secondFrame.attempts.isEmpty)

        XCTAssertEqual(secondFrame.results.count, ManualMeshPreviewReceiptTracker.maximumUnpresentedRevisions)
        XCTAssertTrue(secondFrame.results.allSatisfy {
            if case .observationGap = $0 { return true }
            return false
        }, "A drawable beyond the bounded observation window must suppress first-presentation timing")
        XCTAssertEqual(tracker.unpresentedRevisionCount, 0)
        XCTAssertEqual(tracker.retainedPresentationAttemptCount, 0)
        XCTAssertEqual(tracker.recordPresentation(for: firstFrame.attempts[0], at: 40), .ignored,
                       "A callback released after terminal gap handling cannot produce a receipt")
    }
}
