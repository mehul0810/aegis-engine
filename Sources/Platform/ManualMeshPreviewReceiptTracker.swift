import Foundation

/// Keeps request and drawable-presentation timing separate from mesh staging and GPU ownership.
/// The native host owns Metal callbacks; this value type only correlates bounded identifiers.
struct ManualMeshPreviewReceiptTracker {
    struct RequestID: Hashable, Comparable, Sendable {
        let rawValue: UInt64

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Request: Equatable, Sendable {
        let id: RequestID
        let requestedAt: TimeInterval
    }

    struct PresentationAttempt: Equatable, Sendable {
        let token: UInt64
        let requestID: RequestID
    }

    struct PreparedPresentation: Equatable, Sendable {
        let attempts: [PresentationAttempt]
        let results: [PresentationResult]
    }

    struct Receipt: Equatable, Sendable {
        let requestID: RequestID
        let handle: UInt16
        let requestedAt: TimeInterval
        let stagedAt: TimeInterval
        let stageAndUploadMilliseconds: Double
        let sceneCommandCommittedAt: TimeInterval
        let firstPresentationAt: TimeInterval

        var requestToStageMilliseconds: Double { milliseconds(from: requestedAt, to: stagedAt) }
        var requestToSceneCommandCommitMilliseconds: Double {
            milliseconds(from: requestedAt, to: sceneCommandCommittedAt)
        }
        var requestToFirstPresentationMilliseconds: Double {
            milliseconds(from: requestedAt, to: firstPresentationAt)
        }
        var sceneCommandCommitToPresentationMilliseconds: Double {
            milliseconds(from: sceneCommandCommittedAt, to: firstPresentationAt)
        }

        private func milliseconds(from start: TimeInterval, to end: TimeInterval) -> Double {
            max(0, end - start) * 1_000
        }
    }

    enum PresentationResult: Equatable, Sendable {
        case presented(Receipt)
        case presentationTimingUnavailable(requestID: RequestID, handle: UInt16)
        case observationGap(requestID: RequestID, handle: UInt16)
        case ignored
    }

    static let maximumPendingRequests = 4
    static let maximumUnpresentedRevisions = 8
    /// Counts pending callbacks plus resolved observations needed to rule out an earlier display.
    static let maximumPresentationCallbacks = 8

    private struct Revision {
        let id: RequestID
        let handle: UInt16
        let requestedAt: TimeInterval
        let stagedAt: TimeInterval
        let stageAndUploadMilliseconds: Double
        var superseded = false
    }

    private enum Outcome: Equatable {
        case presented(TimeInterval)
        case notPresented
        case timingUnavailable
    }

    private struct Observation {
        let requestID: RequestID
        var earliestPossiblePresentationAt: TimeInterval?
        var committedAt: TimeInterval?
        var outcome: Outcome?
    }

    private var requests: [Request] = []
    private var revisions: [RequestID: Revision] = [:]
    private var observations: [UInt64: Observation] = [:]
    private var nextRequestValue: UInt64 = 1
    private var nextObservationValue: UInt64 = 1

    var nextRequest: Request? { requests.first }
    var pendingRequestCount: Int { requests.count }
    var unpresentedRevisionCount: Int { revisions.count }
    var retainedPresentationAttemptCount: Int { observations.count }

    /// Enqueue an F5 request. A full queue rejects the request before staging begins.
    mutating func enqueueRequest(at timestamp: TimeInterval) -> Request? {
        guard timestamp.isFinite, timestamp >= 0,
              requests.count < Self.maximumPendingRequests,
              nextRequestValue != 0 else { return nil }
        let request = Request(id: RequestID(rawValue: nextRequestValue), requestedAt: timestamp)
        nextRequestValue = nextRequestValue == .max ? 0 : nextRequestValue + 1
        requests.append(request)
        return request
    }

    /// Completes a request that was unchanged or rejected. It does not change accepted receipts.
    @discardableResult
    mutating func finishRequest(_ id: RequestID) -> Bool {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return false }
        requests.remove(at: index)
        return true
    }

    /// Records a successfully adopted mesh revision. A newer revision supersedes an older version
    /// of the same handle, while submitted drawable observations retain their request IDs.
    @discardableResult
    mutating func adopt(_ id: RequestID, handle: UInt16, stagedAt: TimeInterval,
                        stageAndUploadMilliseconds: Double) -> Bool {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return false }
        let request = requests.remove(at: index)
        for revisionID in revisions.keys.sorted() where revisions[revisionID]?.handle == handle {
            revisions[revisionID]?.superseded = true
        }
        discardSupersededRevisionsWithoutObservations()

        guard stagedAt.isFinite, stagedAt >= request.requestedAt,
              stageAndUploadMilliseconds.isFinite, stageAndUploadMilliseconds >= 0,
              revisions.count < Self.maximumUnpresentedRevisions else { return false }
        revisions[id] = Revision(id: id, handle: handle, requestedAt: request.requestedAt,
                                 stagedAt: stagedAt,
                                 stageAndUploadMilliseconds: stageAndUploadMilliseconds)
        return true
    }

    /// Reserves bounded callbacks for scene drawables while a revision has no positive presentation
    /// candidate. Once the budget is exhausted, that revision gets a terminal gap instead of a
    /// potentially false first-presentation claim.
    mutating func preparePresentationAttempts() -> PreparedPresentation {
        var attempts: [PresentationAttempt] = []
        var results: [PresentationResult] = []
        var available = Self.maximumPresentationCallbacks - observations.count

        for id in revisions.keys.sorted() {
            guard let revision = revisions[id], !revision.superseded,
                  !hasPresentedCandidate(for: id) else { continue }
            guard available > 0, nextObservationValue != 0 else {
                results += terminate(id, as: .observationGap(requestID: id, handle: revision.handle))
                continue
            }
            let token = nextObservationValue
            nextObservationValue = nextObservationValue == .max ? 0 : nextObservationValue + 1
            observations[token] = Observation(requestID: id)
            attempts.append(PresentationAttempt(token: token, requestID: id))
            available -= 1
        }
        return PreparedPresentation(attempts: attempts, results: results)
    }

    /// Records a conservative lower bound and the time `commit()` returned for these drawables.
    mutating func commandCommitted(_ attempts: [PresentationAttempt], at timestamp: TimeInterval,
                                   earliestPresentationBound: TimeInterval? = nil) {
        let lowerBound = earliestPresentationBound ?? timestamp
        guard timestamp.isFinite, timestamp >= 0,
              lowerBound.isFinite, lowerBound >= 0, lowerBound <= timestamp else { return }
        for attempt in attempts {
            guard var observation = observations[attempt.token],
                  observation.requestID == attempt.requestID,
                  observation.outcome == nil else { continue }
            observation.earliestPossiblePresentationAt = lowerBound
            observation.committedAt = timestamp
            observations[attempt.token] = observation
        }
    }

    /// A zero Metal `presentedTime` means this drawable was dropped or not presented. It resolves
    /// that attempt without advancing the receipt; later drawables remain eligible for observation.
    mutating func recordPresentation(for attempt: PresentationAttempt,
                                     at timestamp: TimeInterval) -> PresentationResult {
        guard var observation = observations[attempt.token],
              observation.requestID == attempt.requestID,
              observation.outcome == nil else { return .ignored }
        if timestamp == 0 {
            observation.outcome = .notPresented
            observations[attempt.token] = observation
            return settle(attempt.requestID).first ?? .ignored
        }
        guard timestamp.isFinite, timestamp > 0,
              let committedAt = observation.committedAt,
              committedAt.isFinite, committedAt >= 0,
              timestamp >= committedAt else {
            observation.outcome = .timingUnavailable
            observations[attempt.token] = observation
            return settle(attempt.requestID).first ?? .ignored
        }
        observation.outcome = .presented(timestamp)
        observations[attempt.token] = observation
        return settle(attempt.requestID).first ?? .ignored
    }

    private mutating func settle(_ id: RequestID) -> [PresentationResult] {
        guard let revision = revisions[id] else { return [] }

        let droppedTokens = observations.compactMap { token, observation in
            observation.requestID == id && observation.outcome == .notPresented ? token : nil
        }
        for token in droppedTokens { observations.removeValue(forKey: token) }

        let entries = observations.filter { $0.value.requestID == id }
        let candidates = entries.compactMap { token, observation -> (UInt64, Observation, TimeInterval)? in
            guard case let .presented(timestamp) = observation.outcome else { return nil }
            return (token, observation, timestamp)
        }
        guard let first = candidates.min(by: { $0.2 < $1.2 }) else {
            if revision.superseded { discardSupersededRevisionsWithoutObservations() }
            // A later drawable cannot order itself before an unknown timestamp. Keep waiting
            // only when an already-committed drawable could still present before that unknown.
            let unknowns = entries.compactMap { _, observation -> TimeInterval? in
                guard observation.outcome == .timingUnavailable else { return nil }
                return observation.earliestPossiblePresentationAt
            }
            let hasUnknownWithoutBound = entries.contains { _, observation in
                observation.outcome == .timingUnavailable
                    && observation.earliestPossiblePresentationAt == nil
            }
            guard !unknowns.isEmpty || hasUnknownWithoutBound else { return [] }

            let earliestUnknown = unknowns.min()
            let unavailableResult: PresentationResult = revision.superseded ? .ignored
                : .presentationTimingUnavailable(requestID: id, handle: revision.handle)
            guard !hasUnknownWithoutBound else { return terminate(id, as: unavailableResult) }
            let earlierAttemptMayResolve = entries.contains { _, observation in
                guard observation.outcome == nil else { return false }
                guard let bound = observation.earliestPossiblePresentationAt,
                      let earliestUnknown else { return true }
                return bound <= earliestUnknown
            }
            guard !earlierAttemptMayResolve else { return [] }
            return terminate(id, as: unavailableResult)
        }
        let firstPresentationAt = first.2
        guard let firstCommitAt = first.1.committedAt,
              firstCommitAt.isFinite, firstCommitAt >= revision.stagedAt else {
            return terminate(id, as: revision.superseded ? .ignored
                : .presentationTimingUnavailable(requestID: id, handle: revision.handle))
        }

        let earlierPending = entries.contains { _, observation in
            guard observation.outcome == nil else { return false }
            guard let earliestPossiblePresentationAt = observation.earliestPossiblePresentationAt else {
                return true
            }
            return earliestPossiblePresentationAt <= firstPresentationAt
        }
        guard !earlierPending else { return [] }

        let earlierUnknown = entries.contains { _, observation in
            guard observation.outcome == .timingUnavailable else { return false }
            guard let earliestPossiblePresentationAt = observation.earliestPossiblePresentationAt else {
                return true
            }
            return earliestPossiblePresentationAt <= firstPresentationAt
        }
        guard !earlierUnknown else {
            return terminate(id, as: revision.superseded ? .ignored
                : .presentationTimingUnavailable(requestID: id, handle: revision.handle))
        }

        let receipt = Receipt(requestID: revision.id, handle: revision.handle,
                              requestedAt: revision.requestedAt, stagedAt: revision.stagedAt,
                              stageAndUploadMilliseconds: revision.stageAndUploadMilliseconds,
                              sceneCommandCommittedAt: firstCommitAt,
                              firstPresentationAt: firstPresentationAt)
        return terminate(id, as: .presented(receipt))
    }

    private func hasPresentedCandidate(for id: RequestID) -> Bool {
        observations.values.contains { observation in
            guard observation.requestID == id,
                  case .presented? = observation.outcome else { return false }
            return true
        }
    }

    private mutating func terminate(_ id: RequestID, as result: PresentationResult) -> [PresentationResult] {
        revisions.removeValue(forKey: id)
        observations = observations.filter { $0.value.requestID != id }
        discardSupersededRevisionsWithoutObservations()
        return result == .ignored ? [] : [result]
    }

    private mutating func discardSupersededRevisionsWithoutObservations() {
        let observedIDs = Set(observations.values.map(\.requestID))
        let obsolete = revisions.values.filter { $0.superseded && !observedIDs.contains($0.id) }.map(\.id)
        for id in obsolete { revisions.removeValue(forKey: id) }
    }
}
