import AegisCore
import Foundation
import Darwin
import Dispatch

/// Closes event admission before finalization and waits off the render path for admitted calls
/// to finish their loss accounting. Calls after the cutoff are counted separately.
final class NativeFrameDiagnosticAdmissionGate: @unchecked Sendable {
    struct LossSnapshot: Equatable, Sendable {
        let events: UInt64
        let submissions: UInt64
    }

    private static let closedBit = Int64.min
    private static let activeMask = Int64.max

    private var state: Int64 = 0
    private var droppedEventCount: Int64 = 0
    private var droppedSubmissionCount: Int64 = 0
    private var postCutoffRejectionCount: Int64 = 0
    private let drained = DispatchSemaphore(value: 0)

    /// Nonblocking. A successful entry must be paired with exactly one `leave()`.
    func enter() -> Bool {
        while true {
            let current = OSAtomicAdd64Barrier(0, &state)
            guard current & Self.closedBit == 0 else {
                OSAtomicIncrement64Barrier(&postCutoffRejectionCount)
                return false
            }
            let next = current &+ 1
            if OSAtomicCompareAndSwap64Barrier(current, next, &state) {
                return true
            }
        }
    }

    /// Must be called by an admitted record call before it leaves.
    func noteDrop(submission: Bool) {
        OSAtomicIncrement64Barrier(&droppedEventCount)
        if submission {
            OSAtomicIncrement64Barrier(&droppedSubmissionCount)
        }
    }

    /// Releases one successful `enter()`. Signaling never waits for finalization.
    func leave() {
        let current = OSAtomicDecrement64Barrier(&state)
        if current & Self.closedBit != 0 && current & Self.activeMask == 0 {
            drained.signal()
        }
    }

    /// Returns false when another caller already began finalization.
    func closeAdmissions() -> Bool {
        while true {
            let current = OSAtomicAdd64Barrier(0, &state)
            guard current & Self.closedBit == 0 else { return false }
            if OSAtomicCompareAndSwap64Barrier(current, current | Self.closedBit, &state) {
                return true
            }
        }
    }

    /// Called only off the render path after `closeAdmissions()` succeeds.
    func waitForDrainAndSnapshot(onActiveCallObserved: (() -> Void)? = nil) -> LossSnapshot {
        let current = OSAtomicAdd64Barrier(0, &state)
        precondition(current & Self.closedBit != 0)
        if current & Self.activeMask != 0 {
            onActiveCallObserved?()
            drained.wait()
        }
        let drainedState = OSAtomicAdd64Barrier(0, &state)
        precondition(drainedState & Self.activeMask == 0)
        return LossSnapshot(
            events: UInt64(max(0, OSAtomicAdd64Barrier(0, &droppedEventCount))),
            submissions: UInt64(max(0, OSAtomicAdd64Barrier(0, &droppedSubmissionCount)))
        )
    }

    var postCutoffRejections: UInt64 {
        UInt64(max(0, OSAtomicAdd64Barrier(0, &postCutoffRejectionCount)))
    }
}

/// Opt-in, bounded collector for route-owned native frame observations.
///
/// The collector only records values supplied by its caller. GPU completion is not inferred
/// from submission, and presentation is not inferred from a command-buffer or drawable callback.
/// Record methods use a try-lock and drop the event on contention; serialization happens only
/// when `finish()` is called away from the render path.
final class NativeFrameDiagnosticCollector: @unchecked Sendable {
    static func routeIdentifier(_ id: UInt64) -> String { "route-\(id)" }

    static let maximumPresentationRequests = 50_000
    private static let maximumEventBytes = 64 * 1024 * 1024
    static let measuredWindowStart = 60.0
    static let measuredWindowEnd = 240.0

    enum EvidenceScope: String, Codable, Sendable {
        case synthetic
        case physical
    }

    enum HostProfile: String, Codable, Sendable {
        case synthetic
        case currentDevice = "current_device"
        case m1Max32GB = "m1_max_32gb"
        case baseM18GB = "base_m1_8gb"
    }

    enum OutputMode: String, Codable, Sendable {
        case native
        case reconstructed
    }

    enum TierTransitionReason: String, Codable, Sendable {
        case initial
        case reduceInternalResolution
        case restoreInternalResolution
    }

    struct InternalTier: Equatable, Sendable {
        let id: String
        let width: Int
        let height: Int
        let qualityRank: Int

        static let balanced1920x1080 = InternalTier(id: "balanced_1920x1080",
            width: AdaptiveResolution.Tier.balanced.size.x, height: AdaptiveResolution.Tier.balanced.size.y, qualityRank: 0)
        static let quality2560x1440 = InternalTier(id: "quality_2560x1440",
            width: AdaptiveResolution.Tier.quality.size.x, height: AdaptiveResolution.Tier.quality.size.y, qualityRank: 1)
        static let adaptiveM1MaxTiers = [balanced1920x1080, quality2560x1440]
    }

    /// Structural bounds for the adaptive M1 Max capture format. These are not performance
    /// budgets; a frozen profile supplies those only after an accepted baseline exists.
    struct AdaptiveCapturePolicy: Sendable {
        let reconstructionMethod: String
        let internalTiers: [InternalTier]
        let minimumTierDwellSeconds: Double
        let maximumTierTransitions: Int
        let maximumVisualSamples: Int
        let maximumVisualSampleDrainSeconds: Double

        static let minimumTierDwellSeconds = AdaptiveResolution.minimumDwellSeconds
        static let maximumTierTransitions = AdaptiveResolution.maximumTransitions
        static let maximumVisualSamples = 2
        static let maximumVisualSampleDrainSeconds = 5.0

        init(reconstructionMethod: String, internalTiers: [InternalTier],
             minimumTierDwellSeconds: Double = 5.0,
             maximumTierTransitions: Int = 36,
             maximumVisualSamples: Int = 2,
             maximumVisualSampleDrainSeconds: Double = 5.0) {
            self.reconstructionMethod = reconstructionMethod
            self.internalTiers = internalTiers
            self.minimumTierDwellSeconds = minimumTierDwellSeconds
            self.maximumTierTransitions = maximumTierTransitions
            self.maximumVisualSamples = maximumVisualSamples
            self.maximumVisualSampleDrainSeconds = maximumVisualSampleDrainSeconds
        }
    }

    struct Source: Sendable {
        let commit: String
        let buildID: String
        let binarySHA256: String
        let toolchain: String
    }

    struct Target: Sendable {
        let targetFPS: Int
        let outputMode: OutputMode
        let internalWidth: Int
        let internalHeight: Int
        let outputWidth: Int
        let outputHeight: Int
    }

    struct Metadata: Sendable {
        let captureID: UUID
        let evidenceScope: EvidenceScope
        let hostProfile: HostProfile
        let source: Source
        let hardwareReportSHA256: String
        let routeSHA256: String
        let workloadSHA256: String
        let target: Target
        let adaptiveCapturePolicy: AdaptiveCapturePolicy?

        init(evidenceScope: EvidenceScope, hostProfile: HostProfile, source: Source,
             hardwareReportSHA256: String, routeSHA256: String, workloadSHA256: String,
             target: Target, adaptiveCapturePolicy: AdaptiveCapturePolicy? = nil,
             captureID: UUID = UUID()) {
            self.captureID = captureID
            self.evidenceScope = evidenceScope
            self.hostProfile = hostProfile
            self.source = source
            self.hardwareReportSHA256 = hardwareReportSHA256
            self.routeSHA256 = routeSHA256
            self.workloadSHA256 = workloadSHA256
            self.target = target
            self.adaptiveCapturePolicy = adaptiveCapturePolicy
        }
    }

    struct Limits: Sendable {
        let maximumRequests: Int

        init(maximumRequests: Int = NativeFrameDiagnosticCollector.maximumPresentationRequests) {
            self.maximumRequests = maximumRequests
        }
    }

    struct FrameIdentity: Hashable, Sendable {
        fileprivate let captureID: UUID
        let frameID: UInt64
        let routeFrameID: UInt64
    }

    struct PresentationToken: Hashable, Sendable {
        fileprivate let captureID: UUID
        let value: UInt64
        fileprivate let requestedAtSeconds: Double
        fileprivate let freshFrameIndex: Int?
    }

    struct RenderReceipt: Sendable {
        let frame: FrameIdentity
        let presentationToken: PresentationToken
        var elapsedSeconds: Double { presentationToken.requestedAtSeconds }
    }

    /// Carry the original submission identity with each fixed-mode readback.
    struct FixedPixelSample: Sendable {
        let frame: FrameIdentity
        let width: Int
        let height: Int
        let sha256: String
    }

    enum SubmissionOutcome: Sendable {
        case committed(cpuEndSeconds: Double)
        case aborted
    }

    struct Report: Sendable {
        /// JSONL accepted by `produce-physical-mac-frame-ledger.py` when render timings are available.
        let ledgerJSONL: Data?
        let finalized: Bool
        let acceptedSubmissions: Int
        let renderedFrames: Int
        let presentationRequests: Int
        let callbacksReceived: Int
        let missingGPUCompletions: Int
        let missingPixelDigests: Int
        let missingVisualSamples: Int
        let invalidVisualSamples: Int
        let visualSampleCount: Int
        let missingPresentationCallbacks: Int
        let invalidFrameRecords: Int
        let invalidPresentationRecords: Int
        let frameWindowCovered: Bool
        let presentationWindowCovered: Bool
        let droppedEvents: UInt64
        let droppedSubmissions: UInt64
        let invalidTimestamps: UInt64
        let invalidPairs: UInt64
        let segmentBreaks: UInt64
        let serializationFailed: Bool
        let adaptiveCapture: Bool

        /// True only when the retained source events are sufficient for a complete capture.
        /// The downstream ledger producer remains the authority for joined-frame consistency.
        var captureEvidenceComplete: Bool {
            finalized && ledgerJSONL != nil && droppedEvents == 0 && invalidTimestamps == 0
                && invalidPairs == 0 && segmentBreaks == 0 && missingGPUCompletions == 0
                && (adaptiveCapture
                    ? missingVisualSamples == 0 && invalidVisualSamples == 0
                    : missingPixelDigests == 0)
                && missingPresentationCallbacks == 0
                && invalidFrameRecords == 0 && invalidPresentationRecords == 0
                && frameWindowCovered && presentationWindowCovered
                && callbacksReceived == presentationRequests
        }
    }

    private struct GPUSample {
        let startSeconds: Double
        let endSeconds: Double
        let completedAtRouteSeconds: Double?
    }

    private struct FrameRecord {
        let identity: FrameIdentity
        let presentationToken: UInt64
        let elapsedSeconds: Double
        let cpuStartSeconds: Double
        var submissionOutcome: SubmissionOutcome?
        var gpu: GPUSample?
        let internalWidth: Int?
        let internalHeight: Int?
        let outputWidth: Int?
        let outputHeight: Int?
        let drawableWidth: Int
        let drawableHeight: Int
        var internalPixelSHA256: String?
        var outputPixelSHA256: String?
        let internalTierID: String?
        let transitionReason: TierTransitionReason?
        let frameOutputMode: OutputMode?
        let reconstructionMethod: String?

        var cpuEndSeconds: Double? {
            if case .committed(let end)? = submissionOutcome { return end }
            return nil
        }

        var isAborted: Bool {
            if case .aborted? = submissionOutcome { return true }
            return false
        }
    }

    private struct RepeatRecord {
        let identity: FrameIdentity
        let presentationToken: UInt64
        let elapsedSeconds: Double
        let drawableWidth: Int
        let drawableHeight: Int
    }

    private struct CallbackRecord {
        let presentationToken: UInt64
        let callbackID: UInt64
        let observedIndex: UInt64
        let presentedAtSeconds: Double
    }

    private struct PixelSampleRecord {
        let sampleID: String
        let identity: FrameIdentity
        let presentationToken: UInt64
        let sampledAtSeconds: Double
        let internalPixelSHA256: String
        let outputPixelSHA256: String
    }

    private let metadata: Metadata
    private let limits: Limits
    private let captureID: UUID
    private let admissionGate = NativeFrameDiagnosticAdmissionGate()
    private let lock = NSLock()
    private var invalidTimestampCount: Int64 = 0
    private var invalidPairCount: Int64 = 0
    private var frames: [FrameRecord] = []
    private var repeats: [RepeatRecord] = []
    private var callbacks: [CallbackRecord] = []
    private var pixelSamples: [PixelSampleRecord] = []
    private var segmentBreakCount: UInt64 = 0
    private var lastTierTransitionSeconds: Double?
    private var tierTransitionCount = 0
    private var isFinalized = false

    /// Record calls rejected after finalization admission closed. These are separate from the
    /// frozen loss counts in `Report`, which include only calls admitted before the cutoff.
    var postCutoffRejections: UInt64 { admissionGate.postCutoffRejections }

    init(metadata: Metadata, limits: Limits = Limits()) throws {
        guard (1...Self.maximumPresentationRequests).contains(limits.maximumRequests),
              Self.valid(metadata) else {
            throw InitializationError.invalidMetadataOrLimits
        }
        self.metadata = metadata
        self.limits = limits
        self.captureID = metadata.captureID
        // Reserve capture capacity off the render path so successful record calls do not grow
        // arrays or allocate their backing storage while a frame is being submitted.
        frames.reserveCapacity(limits.maximumRequests)
        repeats.reserveCapacity(limits.maximumRequests)
        callbacks.reserveCapacity(limits.maximumRequests)
    }

    enum InitializationError: Error {
        case invalidMetadataOrLimits
    }

    /// Records newly rendered content and creates its first presentation request identity.
    /// A missing CPU end time reserves the receipt for callback registration before commit.
    /// The owner must resolve that reservation. Route time is host-monotonic from route start.
    /// Pixel digests cover decoded pixels, or are nil until measured.
    func recordFreshRender(routeFrameID: UInt64, elapsedSeconds: Double,
                           cpuStartSeconds: Double, cpuEndSeconds: Double?,
                           internalWidth: Int?, internalHeight: Int?,
                           outputWidth: Int?, outputHeight: Int?,
                           drawableWidth: Int, drawableHeight: Int,
                           internalPixelSHA256: String?, outputPixelSHA256: String?,
                           internalTierID: String? = nil, transitionReason: TierTransitionReason? = nil,
                           outputMode: OutputMode? = nil, reconstructionMethod: String? = nil,
                           deriveSnapshotTier: Bool = false) -> RenderReceipt? {
        guard admissionGate.enter() else { return nil }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop(submission: true)
            return nil
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop(submission: true)
            return nil
        }
        guard Self.validRouteTime(elapsedSeconds) else {
            OSAtomicIncrement64Barrier(&invalidTimestampCount)
            noteDrop(submission: true)
            return nil
        }
        guard cpuStartSeconds.isFinite, cpuStartSeconds >= 0,
              cpuEndSeconds.map({ Self.validPair(cpuStartSeconds, $0) }) ?? true,
              Self.validDimension(internalWidth), Self.validDimension(internalHeight),
              Self.validDimension(outputWidth), Self.validDimension(outputHeight),
              drawableWidth > 0, drawableHeight > 0,
              Self.validPixelDigest(internalPixelSHA256), Self.validPixelDigest(outputPixelSHA256) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop(submission: true)
            return nil
        }
        // Only the snapshot adapter derives a transition. Explicit event streams
        // must still supply the exact tier and reason themselves.
        var internalTierID = internalTierID
        var transitionReason = transitionReason
        if deriveSnapshotTier, let policy = metadata.adaptiveCapturePolicy,
           let tier = policy.internalTiers.first(where: { $0.width == internalWidth && $0.height == internalHeight }) {
            internalTierID = tier.id
            if let previous = frames.last {
                if previous.internalTierID != tier.id {
                    transitionReason = tier.qualityRank == 0 ? .reduceInternalResolution : .restoreInternalResolution
                }
            } else if tier.width == metadata.target.internalWidth && tier.height == metadata.target.internalHeight {
                transitionReason = .initial
            }
        }
        guard Self.validFrameContract(metadata: metadata, elapsedSeconds: elapsedSeconds,
                                      internalPixelSHA256: internalPixelSHA256,
                                      outputPixelSHA256: outputPixelSHA256,
                                      internalWidth: internalWidth, internalHeight: internalHeight,
                                      outputWidth: outputWidth, outputHeight: outputHeight,
                                      drawableWidth: drawableWidth, drawableHeight: drawableHeight,
                                      internalTierID: internalTierID, transitionReason: transitionReason,
                                      outputMode: outputMode, reconstructionMethod: reconstructionMethod,
                                      previousFrame: frames.last, lastTierTransitionSeconds: lastTierTransitionSeconds,
                                      tierTransitionCount: tierTransitionCount) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop(submission: true)
            return nil
        }
        guard frames.count + repeats.count < limits.maximumRequests else {
            noteDrop(submission: true)
            return nil
        }

        let frameIndex = frames.count
        let frameID = UInt64(frameIndex + 1)
        let tokenValue = UInt64(frames.count + repeats.count + 1)
        let identity = FrameIdentity(captureID: captureID, frameID: frameID, routeFrameID: routeFrameID)
        frames.append(FrameRecord(identity: identity, presentationToken: tokenValue,
                                  elapsedSeconds: elapsedSeconds, cpuStartSeconds: cpuStartSeconds,
                                  submissionOutcome: cpuEndSeconds.map { .committed(cpuEndSeconds: $0) }, gpu: nil,
                                  internalWidth: internalWidth, internalHeight: internalHeight,
                                  outputWidth: outputWidth, outputHeight: outputHeight,
                                  drawableWidth: drawableWidth, drawableHeight: drawableHeight,
                                  internalPixelSHA256: internalPixelSHA256,
                                  outputPixelSHA256: outputPixelSHA256,
                                  internalTierID: internalTierID,
                                  transitionReason: transitionReason,
                                  frameOutputMode: outputMode,
                                  reconstructionMethod: reconstructionMethod))
        if transitionReason == .initial {
            lastTierTransitionSeconds = elapsedSeconds
        } else if transitionReason == .reduceInternalResolution || transitionReason == .restoreInternalResolution {
            tierTransitionCount += 1
            lastTierTransitionSeconds = elapsedSeconds
        }
        return RenderReceipt(frame: identity,
                             presentationToken: PresentationToken(captureID: captureID, value: tokenValue,
                                                                  requestedAtSeconds: elapsedSeconds,
                                                                  freshFrameIndex: frameIndex))
    }

    /// Settles a pending receipt exactly once. Callback outcomes already joined to the slot
    /// remain available after commit. An abort cannot be converted into a committed frame.
    func resolveFreshRender(_ frame: FrameIdentity, outcome: SubmissionOutcome) -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        guard frame.captureID == captureID, frame.frameID > 0, frame.frameID <= UInt64(frames.count) else {
            return false
        }
        let index = Int(frame.frameID - 1)
        guard frames[index].identity == frame, frames[index].submissionOutcome == nil else { return false }
        if case let .committed(end) = outcome, !Self.validPair(frames[index].cpuStartSeconds, end) {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        frames[index].submissionOutcome = outcome
        return true
    }

    /// Associates an actual command-buffer GPU timing pair with a submitted frame. Missing GPU
    /// timing is left absent; this collector never substitutes CPU time or completion time.
    @discardableResult
    func recordGPUCompletion(for frame: FrameIdentity, startSeconds: Double, endSeconds: Double,
                             completedAtRouteSeconds: Double? = nil) -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop()
            return false
        }
        guard frame.captureID == captureID, frame.frameID > 0,
              frame.frameID <= UInt64(frames.count),
              frames[Int(frame.frameID - 1)].identity == frame else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        let completionTimeIsValid: Bool
        if let policy = metadata.adaptiveCapturePolicy {
            if let completedAtRouteSeconds {
                completionTimeIsValid = Self.validDrainTime(completedAtRouteSeconds, policy: policy)
                    && completedAtRouteSeconds >= frames[Int(frame.frameID - 1)].elapsedSeconds
            } else {
                completionTimeIsValid = false
            }
        } else {
            completionTimeIsValid = completedAtRouteSeconds == nil
        }
        guard Self.validPair(startSeconds, endSeconds), startSeconds > 0, completionTimeIsValid else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        let index = Int(frame.frameID - 1)
        guard !frames[index].isAborted, frames[index].gpu == nil else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        frames[index].gpu = GPUSample(startSeconds: startSeconds, endSeconds: endSeconds,
                                      completedAtRouteSeconds: completedAtRouteSeconds)
        return true
    }

    /// Only a successful GPU callback makes the shared staging bytes readable. Require the
    /// resource reading to lie inside this submission, even when it lies in the wider route window.
    func acceptsReplayObservation(for frame: FrameIdentity, sampledAt: Double, elapsed: Double,
                                  requiresNativeOutput: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Resource counters apply to either output mode. Direct SDR observations
        // still require a fixed native target.
        guard !isFinalized,
              !requiresNativeOutput || (metadata.adaptiveCapturePolicy == nil && metadata.target.outputMode == .native),
              frame.captureID == captureID, frame.frameID > 0, frame.frameID <= UInt64(frames.count),
              Self.validRouteTime(elapsed) else { return false }
        let record = frames[Int(frame.frameID - 1)]
        guard record.identity == frame, record.gpu != nil, let end = record.cpuEndSeconds else { return false }
        return elapsed >= record.elapsedSeconds && sampledAt >= record.cpuStartSeconds && sampledAt <= end
    }

    /// Fill an empty v1 pair atomically after both commit and GPU completion have settled.
    /// The producer hashes the two decoded images outside the collector lock.
    func recordFixedPixelPair(internalSample: FixedPixelSample, outputSample: FixedPixelSample) -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        let frame = internalSample.frame
        guard !isFinalized, metadata.adaptiveCapturePolicy == nil,
              frame == outputSample.frame, frame.captureID == captureID,
              frame.frameID > 0, frame.frameID <= UInt64(frames.count) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        let index = Int(frame.frameID - 1)
        let record = frames[index]
        guard record.identity == frame, record.cpuEndSeconds != nil, record.gpu != nil,
              record.internalPixelSHA256 == nil, record.outputPixelSHA256 == nil,
              record.internalWidth == internalSample.width, record.internalHeight == internalSample.height,
              record.outputWidth == outputSample.width, record.outputHeight == outputSample.height,
              Self.validDigest(internalSample.sha256), Self.validDigest(outputSample.sha256) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        frames[index].internalPixelSHA256 = internalSample.sha256
        frames[index].outputPixelSHA256 = outputSample.sha256
        return true
    }

    /// Records a sparse decoded-pixel sample after GPU completion. The collector accepts only
    /// digests and joins the sample to the original frame and presentation identity; it never
    /// reads a drawable or performs readback in the measured render call.
    // Called only at closeout, at most once per declared tier.
    func canReadSnapshot(_ receipt: RenderReceipt) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let id = receipt.frame
        guard !isFinalized, id.captureID == captureID, id.frameID > 0,
              id.frameID <= UInt64(frames.count) else { return false }
        let row = frames[Int(id.frameID - 1)]
        return row.identity == id && row.cpuEndSeconds != nil && row.gpu?.completedAtRouteSeconds != nil
            && row.presentationToken == receipt.presentationToken.value
            && callbacks.contains { $0.presentationToken == row.presentationToken }
    }

    @discardableResult
    func recordPixelSample(for frame: FrameIdentity, presentationToken: PresentationToken,
                           sampleID: String, sampledAtSeconds: Double,
                           internalWidth: Int, internalHeight: Int,
                           outputWidth: Int, outputHeight: Int,
                           internalPixelSHA256: String, outputPixelSHA256: String) -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop()
            return false
        }
        guard let policy = metadata.adaptiveCapturePolicy,
              frame.captureID == captureID, presentationToken.captureID == captureID, frame.frameID > 0,
              frame.frameID <= UInt64(frames.count) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            return false
        }
        let record = frames[Int(frame.frameID - 1)]
        let tokenMatchesFrame = record.presentationToken == presentationToken.value
        let sampleIDBytes = sampleID.utf8
        let hasTokenPrefix = sampleIDBytes.first.map { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        } ?? false
        guard record.identity == frame,
              !record.isAborted,
              tokenMatchesFrame,
              record.internalTierID != nil,
              record.internalWidth == internalWidth, record.internalHeight == internalHeight,
              record.outputWidth == outputWidth, record.outputHeight == outputHeight,
              outputWidth == metadata.target.outputWidth, outputHeight == metadata.target.outputHeight,
              Self.validDigest(internalPixelSHA256), Self.validDigest(outputPixelSHA256),
              Self.validDrainTime(sampledAtSeconds, policy: policy), sampledAtSeconds >= record.elapsedSeconds,
              hasTokenPrefix, sampleIDBytes.count <= 128,
              sampleIDBytes.dropFirst().allSatisfy({ byte in
                  (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90)
                      || (byte >= 97 && byte <= 122) || byte == 45 || byte == 46 || byte == 95 || byte == 58
              }) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            return false
        }
        guard pixelSamples.count < policy.maximumVisualSamples,
              !pixelSamples.contains(where: { existing in
                  existing.sampleID == sampleID || existing.identity.frameID == frame.frameID
                      || frames.first(where: { $0.identity == existing.identity })?.internalTierID == record.internalTierID
              }) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            return false
        }
        pixelSamples.append(PixelSampleRecord(sampleID: sampleID, identity: frame,
                                              presentationToken: presentationToken.value,
                                              sampledAtSeconds: sampledAtSeconds,
                                              internalPixelSHA256: internalPixelSHA256,
                                              outputPixelSHA256: outputPixelSHA256))
        return true
    }

    /// Records a new drawable request that reuses a previously rendered frame identity.
    /// Repeats receive their own token and do not add a rendered-frame row.
    func recordRepeat(of frame: FrameIdentity, elapsedSeconds: Double,
                      drawableWidth: Int, drawableHeight: Int) -> PresentationToken? {
        guard admissionGate.enter() else { return nil }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop(submission: true)
            return nil
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop(submission: true)
            return nil
        }
        guard Self.validRouteTime(elapsedSeconds) else {
            OSAtomicIncrement64Barrier(&invalidTimestampCount)
            noteDrop(submission: true)
            return nil
        }
        guard frame.captureID == captureID, frame.frameID > 0,
              frame.frameID <= UInt64(frames.count),
              frames[Int(frame.frameID - 1)].identity == frame,
              frames[Int(frame.frameID - 1)].cpuEndSeconds != nil,
              drawableWidth > 0, drawableHeight > 0,
              elapsedSeconds >= frames[Int(frame.frameID - 1)].elapsedSeconds else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop(submission: true)
            return nil
        }
        guard frames.count + repeats.count < limits.maximumRequests else {
            noteDrop(submission: true)
            return nil
        }

        let tokenValue = UInt64(frames.count + repeats.count + 1)
        repeats.append(RepeatRecord(identity: frame, presentationToken: tokenValue,
                                    elapsedSeconds: elapsedSeconds,
                                    drawableWidth: drawableWidth, drawableHeight: drawableHeight))
        return PresentationToken(captureID: captureID, value: tokenValue, requestedAtSeconds: elapsedSeconds,
                                 freshFrameIndex: nil)
    }

    /// Records only an actual display-presented callback supplied by the host. The timestamp
    /// must already be expressed in host-monotonic seconds from route start.
    @discardableResult
    func recordPresented(_ token: PresentationToken, at presentedAtSeconds: Double) -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop()
            return false
        }
        guard token.captureID == captureID, token.value > 0,
              token.value <= UInt64(frames.count + repeats.count),
              token.freshFrameIndex.map({ index in
                  frames.indices.contains(index) && frames[index].presentationToken == token.value && !frames[index].isAborted
              }) ?? true else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        guard Self.validRouteTime(presentedAtSeconds) else {
            OSAtomicIncrement64Barrier(&invalidTimestampCount)
            noteDrop()
            return false
        }
        guard presentedAtSeconds >= token.requestedAtSeconds else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        guard callbacks.count < limits.maximumRequests else {
            noteDrop()
            return false
        }
        let callbackID = UInt64(callbacks.count + 1)
        callbacks.append(CallbackRecord(presentationToken: token.value, callbackID: callbackID,
                                        observedIndex: callbackID, presentedAtSeconds: presentedAtSeconds))
        return true
    }

    /// Records a route pause or capture segment boundary. The v1 ledger treats any such boundary
    /// as incomplete rather than bridging elapsed-time gaps.
    @discardableResult
    func recordSegmentBreak() -> Bool {
        guard admissionGate.enter() else { return false }
        defer { admissionGate.leave() }
        guard lock.try() else {
            noteDrop()
            return false
        }
        defer { lock.unlock() }
        guard !isFinalized else {
            noteDrop()
            return false
        }
        guard segmentBreakCount < UInt64(limits.maximumRequests) else {
            noteDrop()
            return false
        }
        segmentBreakCount += 1
        return true
    }

    /// Freezes the records and serializes their v1 event stream off the render path. Stop event
    /// producers before finalizing. A second call returns nil; later record calls are rejected.
    func finish() -> Report? {
        guard admissionGate.closeAdmissions() else { return nil }
        let lossSnapshot = admissionGate.waitForDrainAndSnapshot()
        lock.lock()
        guard !isFinalized else {
            lock.unlock()
            return nil
        }
        isFinalized = true
        let reservedFrames = self.frames
        let repeats = self.repeats
        let observedCallbacks = self.callbacks
        let pixelSamples = self.pixelSamples
        let segmentBreaks = segmentBreakCount
        let invalidTimestamps = UInt64(max(0, OSAtomicAdd64Barrier(0, &invalidTimestampCount)))
        let invalidPairs = UInt64(max(0, OSAtomicAdd64Barrier(0, &invalidPairCount)))
        lock.unlock()

        let uncommitted = reservedFrames.lazy.filter { $0.cpuEndSeconds == nil }.count
        let frames = uncommitted == 0 ? reservedFrames : reservedFrames.filter { $0.cpuEndSeconds != nil }
        let dropped = lossSnapshot.events + UInt64(uncommitted)
        let droppedSubmissions = lossSnapshot.submissions + UInt64(uncommitted)
        let requestByToken = Self.requestsByToken(frames: frames, repeats: repeats)
        let callbacks = uncommitted == 0 ? observedCallbacks
            : observedCallbacks.filter { requestByToken[$0.presentationToken] != nil }
        let missingGPU = frames.lazy.filter { $0.gpu == nil }.count
        let missingPixelDigests = metadata.adaptiveCapturePolicy == nil
            ? frames.lazy.filter { $0.internalPixelSHA256 == nil || $0.outputPixelSHA256 == nil }.count
            : 0
        let requestCount = frames.count + repeats.count
        let joinedTokens = Set(callbacks.map(\.presentationToken))
        let missingCallbacks = max(0, requestCount - joinedTokens.count)
        let invalidFrames = Self.invalidFrameCount(frames, target: metadata.target,
                                                   adaptivePolicy: metadata.adaptiveCapturePolicy)
        let frameWindowCovered = Self.coversMeasuredWindow(frames.map(\.elapsedSeconds))
        let invalidPresentations = Self.invalidPresentationCount(callbacks, requests: requestByToken,
                                                                 target: metadata.target)
        let visualSampleStatus = Self.visualSampleStatus(pixelSamples, frames: frames, repeats: repeats,
                                                         callbacks: callbacks, requests: requestByToken,
                                                         target: metadata.target, policy: metadata.adaptiveCapturePolicy)
        let presentationWindowCovered = Self.coversMeasuredWindow(
            callbacks.filter { requestByToken[$0.presentationToken] != nil }
                .map(\.presentedAtSeconds)
        )
        // The v1/v2 streams require a measured CPU end and contiguous frame IDs. A reservation
        // that never committed cannot be serialized under those identities.
        var encoded: Data? = nil
        if uncommitted == 0 {
            encoded = try? Self.encodeLedger(metadata: metadata, frames: frames, repeats: repeats,
                                             callbacks: callbacks, pixelSamples: pixelSamples,
                                             segmentBreaks: segmentBreaks,
                                             droppedEvents: dropped, invalidTimestamps: invalidTimestamps,
                                             invalidPairs: invalidPairs)
        }
        return Report(ledgerJSONL: encoded, finalized: true,
                      acceptedSubmissions: requestCount, renderedFrames: frames.count,
                      presentationRequests: requestCount, callbacksReceived: callbacks.count,
                      missingGPUCompletions: missingGPU,
                      missingPixelDigests: missingPixelDigests,
                      missingVisualSamples: visualSampleStatus.missing,
                      invalidVisualSamples: visualSampleStatus.invalid,
                      visualSampleCount: pixelSamples.count,
                      missingPresentationCallbacks: missingCallbacks,
                      invalidFrameRecords: invalidFrames,
                      invalidPresentationRecords: invalidPresentations,
                      frameWindowCovered: frameWindowCovered,
                      presentationWindowCovered: presentationWindowCovered,
                      droppedEvents: dropped, droppedSubmissions: droppedSubmissions,
                      invalidTimestamps: invalidTimestamps, invalidPairs: invalidPairs,
                      segmentBreaks: segmentBreaks, serializationFailed: uncommitted == 0 && encoded == nil,
                      adaptiveCapture: metadata.adaptiveCapturePolicy != nil)
    }

    private func noteDrop(submission: Bool = false) {
        admissionGate.noteDrop(submission: submission)
    }

    private static func valid(_ metadata: Metadata) -> Bool {
        let source = metadata.source
        let target = metadata.target
        let physicalPairIsValid: Bool
        switch metadata.hostProfile {
        case .synthetic:
            physicalPairIsValid = metadata.evidenceScope == .synthetic
        case .currentDevice:
            // Current-device captures are fixed native diagnostics at the actual
            // bounded extent. They do not qualify a frozen hardware target.
            physicalPairIsValid = metadata.evidenceScope == .physical
                && metadata.adaptiveCapturePolicy == nil
                && [30, 60, 120].contains(target.targetFPS)
                && target.outputMode == .native
                && (1...3840).contains(target.outputWidth)
                && (1...2160).contains(target.outputHeight)
                && target.internalWidth == target.outputWidth
                && target.internalHeight == target.outputHeight
        case .m1Max32GB:
            if let policy = metadata.adaptiveCapturePolicy {
                physicalPairIsValid = metadata.evidenceScope == .physical
                    && target.targetFPS == 60 && target.outputMode == .reconstructed
                    && (target.outputWidth, target.outputHeight) == (3840, 2160)
                    && policy.reconstructionMethod == policy.reconstructionMethod.trimmingCharacters(in: .whitespacesAndNewlines)
                    && !policy.reconstructionMethod.isEmpty
                    && policy.internalTiers == InternalTier.adaptiveM1MaxTiers
                    && policy.minimumTierDwellSeconds == AdaptiveCapturePolicy.minimumTierDwellSeconds
                    && policy.maximumTierTransitions == AdaptiveCapturePolicy.maximumTierTransitions
                    && policy.maximumVisualSamples == AdaptiveCapturePolicy.maximumVisualSamples
                    && policy.maximumVisualSampleDrainSeconds == AdaptiveCapturePolicy.maximumVisualSampleDrainSeconds
            } else {
                physicalPairIsValid = metadata.evidenceScope == .physical
                    && target.targetFPS == 60 && target.outputMode == .native
                    && (target.internalWidth, target.internalHeight, target.outputWidth, target.outputHeight)
                        == (3840, 2160, 3840, 2160)
            }
        case .baseM18GB:
            physicalPairIsValid = metadata.adaptiveCapturePolicy == nil
                && metadata.evidenceScope == .physical
                && target.targetFPS == 30 && target.outputMode == .reconstructed
                && target.outputWidth == 3840 && target.outputHeight == 2160
                && target.internalWidth < target.outputWidth && target.internalHeight < target.outputHeight
        }
        return physicalPairIsValid
            && validDigest(source.commit, length: 40)
            && validNonEmpty(source.buildID, maximumBytes: 256)
            && validDigest(source.binarySHA256)
            && validNonEmpty(source.toolchain, maximumBytes: 256)
            && validDigest(metadata.hardwareReportSHA256)
            && validDigest(metadata.routeSHA256)
            && validDigest(metadata.workloadSHA256)
            && target.targetFPS > 0 && target.targetFPS <= 120
            && target.internalWidth > 0 && target.internalHeight > 0
            && target.outputWidth > 0 && target.outputHeight > 0
    }

    private static func validNonEmpty(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumBytes
    }

    private static func validDigest(_ value: String, length: Int = 64) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    private static func validPixelDigest(_ value: String?) -> Bool {
        guard let value else { return true }
        return validDigest(value)
    }

    private static func validDimension(_ value: Int?) -> Bool {
        guard let value else { return true }
        return value > 0
    }

    private static func validFrameContract(metadata: Metadata, elapsedSeconds: Double,
                                           internalPixelSHA256: String?, outputPixelSHA256: String?,
                                           internalWidth: Int?, internalHeight: Int?,
                                           outputWidth: Int?, outputHeight: Int?,
                                           drawableWidth: Int, drawableHeight: Int,
                                           internalTierID: String?, transitionReason: TierTransitionReason?,
                                           outputMode: OutputMode?, reconstructionMethod: String?,
                                           previousFrame: FrameRecord?, lastTierTransitionSeconds: Double?,
                                           tierTransitionCount: Int) -> Bool {
        guard let policy = metadata.adaptiveCapturePolicy else {
            return internalTierID == nil && transitionReason == nil && outputMode == nil
                && reconstructionMethod == nil
        }
        guard let internalTierID,
              internalPixelSHA256 == nil, outputPixelSHA256 == nil,
              outputMode == metadata.target.outputMode,
              reconstructionMethod == policy.reconstructionMethod,
              outputWidth == metadata.target.outputWidth, outputHeight == metadata.target.outputHeight,
              drawableWidth == metadata.target.outputWidth, drawableHeight == metadata.target.outputHeight,
              let tier = policy.internalTiers.first(where: { $0.id == internalTierID }),
              internalWidth == tier.width, internalHeight == tier.height else { return false }
        guard let previousFrame else { return transitionReason == .initial }
        guard let previousTierID = previousFrame.internalTierID,
              let previousTier = policy.internalTiers.first(where: { $0.id == previousTierID }) else { return false }
        if tier.id == previousTier.id { return transitionReason == nil }
        guard transitionReason == (tier.qualityRank < previousTier.qualityRank
                                   ? .reduceInternalResolution : .restoreInternalResolution),
              tierTransitionCount < policy.maximumTierTransitions else { return false }
        let previousTransitionTime = lastTierTransitionSeconds ?? previousFrame.elapsedSeconds
        return elapsedSeconds - previousTransitionTime >= policy.minimumTierDwellSeconds
    }

    static func validRouteTime(_ value: Double) -> Bool {
        value.isFinite && value >= measuredWindowStart && value <= measuredWindowEnd
    }

    private static func validDrainTime(_ value: Double?, policy: AdaptiveCapturePolicy) -> Bool {
        guard let value, value.isFinite else { return false }
        return value >= measuredWindowStart
            && value <= measuredWindowEnd + policy.maximumVisualSampleDrainSeconds
    }

    private static func validPair(_ start: Double, _ end: Double) -> Bool {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return false }
        let milliseconds = (end - start) * 1_000
        return milliseconds.isFinite && milliseconds > 0
    }

    static func coversMeasuredWindow(_ values: [Double]) -> Bool {
        guard let first = values.min(), let last = values.max() else { return false }
        return first <= measuredWindowStart + 1 && last >= measuredWindowEnd - 1
    }

    private static func invalidFrameCount(_ frames: [FrameRecord], target: Target,
                                          adaptivePolicy: AdaptiveCapturePolicy?) -> Int {
        var invalid = 0
        var previousElapsed: Double?
        for frame in frames {
            if let previousElapsed, frame.elapsedSeconds <= previousElapsed { invalid += 1 }
            previousElapsed = frame.elapsedSeconds
            let invalidInternal = adaptivePolicy == nil
                ? frame.internalWidth != target.internalWidth || frame.internalHeight != target.internalHeight
                : !(adaptivePolicy?.internalTiers.contains(where: {
                    $0.id == frame.internalTierID && $0.width == frame.internalWidth && $0.height == frame.internalHeight
                }) ?? false)
            let invalidOutput = frame.outputWidth != target.outputWidth || frame.outputHeight != target.outputHeight
                || frame.drawableWidth != target.outputWidth || frame.drawableHeight != target.outputHeight
            if invalidInternal || invalidOutput {
                invalid += 1
            }
        }
        return invalid
    }

    private static func requestsByToken(frames: [FrameRecord], repeats: [RepeatRecord])
        -> [UInt64: (frameID: UInt64, elapsedSeconds: Double, drawableWidth: Int, drawableHeight: Int)] {
        var requests: [UInt64: (frameID: UInt64, elapsedSeconds: Double, drawableWidth: Int, drawableHeight: Int)] = [:]
        requests.reserveCapacity(frames.count + repeats.count)
        for frame in frames {
            requests[frame.presentationToken] = (frame.identity.frameID, frame.elapsedSeconds,
                                                 frame.drawableWidth, frame.drawableHeight)
        }
        for repeated in repeats {
            requests[repeated.presentationToken] = (repeated.identity.frameID, repeated.elapsedSeconds,
                                                     repeated.drawableWidth, repeated.drawableHeight)
        }
        return requests
    }

    private static func invalidPresentationCount(
        _ callbacks: [CallbackRecord],
        requests: [UInt64: (frameID: UInt64, elapsedSeconds: Double, drawableWidth: Int, drawableHeight: Int)],
        target: Target
    ) -> Int {
        var invalid = 0
        var firstCallbackByToken: [UInt64: CallbackRecord] = [:]
        firstCallbackByToken.reserveCapacity(min(callbacks.count, requests.count))
        for callback in callbacks {
            guard let request = requests[callback.presentationToken] else {
                invalid += 1
                continue
            }
            guard firstCallbackByToken[callback.presentationToken] == nil else {
                invalid += 1
                continue
            }
            firstCallbackByToken[callback.presentationToken] = callback
            if callback.presentedAtSeconds < request.elapsedSeconds { invalid += 1 }
        }

        let ordered = firstCallbackByToken.values.sorted { $0.presentedAtSeconds < $1.presentedAtSeconds }
        for pair in zip(ordered, ordered.dropFirst()) {
            if pair.0.presentedAtSeconds >= pair.1.presentedAtSeconds { invalid += 1 }
            if let previous = requests[pair.0.presentationToken],
               let current = requests[pair.1.presentationToken], current.frameID < previous.frameID {
                invalid += 1
            }
        }
        for callback in ordered {
            if let request = requests[callback.presentationToken],
               (request.drawableWidth != target.outputWidth || request.drawableHeight != target.outputHeight) {
                invalid += 1
            }
        }
        return invalid
    }

    private struct VisualSampleStatus {
        let missing: Int
        let invalid: Int
    }

    private static func visualSampleStatus(_ samples: [PixelSampleRecord], frames: [FrameRecord],
                                           repeats: [RepeatRecord], callbacks: [CallbackRecord],
                                           requests: [UInt64: (frameID: UInt64, elapsedSeconds: Double,
                                                              drawableWidth: Int, drawableHeight: Int)], target: Target,
                                           policy: AdaptiveCapturePolicy?) -> VisualSampleStatus {
        guard let policy else { return VisualSampleStatus(missing: 0, invalid: 0) }
        let framesByID = Dictionary(uniqueKeysWithValues: frames.map { ($0.identity.frameID, $0) })
        let callbacksByToken = Dictionary(callbacks.map { ($0.presentationToken, $0) }, uniquingKeysWith: { first, _ in first })
        let presentedFreshFrames = Set(callbacks.compactMap { requests[$0.presentationToken]?.frameID })
        let usedTiers = Set(frames.compactMap { presentedFreshFrames.contains($0.identity.frameID) ? $0.internalTierID : nil })
        var validTiers = Set<String>()
        var sampleIDs = Set<String>()
        var sampledFrames = Set<UInt64>()
        var invalid = 0
        for sample in samples {
            guard sampleIDs.insert(sample.sampleID).inserted,
                  sampledFrames.insert(sample.identity.frameID).inserted,
                  let frame = framesByID[sample.identity.frameID],
                  frame.identity == sample.identity,
                  let request = requests[sample.presentationToken],
                  request.frameID == frame.identity.frameID,
                  let tierID = frame.internalTierID,
                  !validTiers.contains(tierID),
                  let gpuCompletion = frame.gpu?.completedAtRouteSeconds,
                  sample.sampledAtSeconds >= gpuCompletion,
                  let callback = callbacksByToken[sample.presentationToken],
                  request.drawableWidth == target.outputWidth,
                  request.drawableHeight == target.outputHeight,
                  sample.sampledAtSeconds >= callback.presentedAtSeconds,
                  Self.validDrainTime(sample.sampledAtSeconds, policy: policy),
                  Self.validDigest(sample.internalPixelSHA256), Self.validDigest(sample.outputPixelSHA256),
                  frame.internalWidth == policy.internalTiers.first(where: { $0.id == tierID })?.width,
                  frame.internalHeight == policy.internalTiers.first(where: { $0.id == tierID })?.height,
                  frame.outputWidth == target.outputWidth,
                  frame.outputHeight == target.outputHeight else {
                invalid += 1
                continue
            }
            validTiers.insert(tierID)
        }
        return VisualSampleStatus(missing: usedTiers.subtracting(validTiers).count, invalid: invalid)
    }

    private static func encodeLedger(metadata: Metadata, frames: [FrameRecord], repeats: [RepeatRecord],
                                     callbacks: [CallbackRecord], pixelSamples: [PixelSampleRecord],
                                     segmentBreaks: UInt64,
                                     droppedEvents: UInt64, invalidTimestamps: UInt64,
                                     invalidPairs: UInt64) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var output = Data()
        func appendLine<T: Encodable>(_ event: T) throws {
            let line = try encoder.encode(event)
            guard line.count < 4096, output.count <= maximumEventBytes - line.count - 1 else {
                throw EncodingError.eventStreamTooLarge
            }
            output.append(line)
            output.append(0x0A)
        }

        try appendLine(Header(metadata))
        for frame in frames {
            guard let end = frame.cpuEndSeconds else { throw EncodingError.uncommittedFrame }
            if metadata.adaptiveCapturePolicy == nil {
                try appendLine(RenderEvent(frame, cpuEndSeconds: end))
            } else {
                try appendLine(AdaptiveRenderEvent(frame, cpuEndSeconds: end))
            }
        }
        for repeated in repeats {
            try appendLine(RepeatEvent(repeated))
        }
        for callback in callbacks {
            try appendLine(PresentedEvent(callback))
        }
        if let policy = metadata.adaptiveCapturePolicy {
            for sample in pixelSamples {
                try appendLine(VisualSampleEvent(captureID: metadata.captureID, sample: sample, frames: frames,
                                                 policy: policy))
            }
        }
        // The existing v1 ledger has no generic dropped-event counter. Use its conservative
        // incompleteness sentinel for any collector loss; Report retains the exact drop count.
        let excluded = droppedEvents == 0 ? UInt64(0) : max(1, droppedEvents)
        if let policy = metadata.adaptiveCapturePolicy {
            try appendLine(AdaptiveSummaryEvent(acceptedSubmissions: frames.count + repeats.count,
                                                renderedFrames: frames.count,
                                                presentationRequests: frames.count + repeats.count,
                                                callbacksReceived: callbacks.count,
                                                excludedSubmissions: excluded,
                                                invalidTimestamps: invalidTimestamps,
                                                invalidPairs: invalidPairs,
                                                segmentBreaks: segmentBreaks,
                                                visualSamplesRecorded: pixelSamples.count,
                                                visualSampleDrainSeconds: policy.maximumVisualSampleDrainSeconds))
        } else {
            try appendLine(SummaryEvent(acceptedSubmissions: frames.count + repeats.count,
                                        renderedFrames: frames.count,
                                        presentationRequests: frames.count + repeats.count,
                                        callbacksReceived: callbacks.count,
                                        excludedSubmissions: excluded,
                                        invalidTimestamps: invalidTimestamps,
                                        invalidPairs: invalidPairs,
                                        segmentBreaks: segmentBreaks))
        }
        return output
    }

    private enum EncodingError: Error {
        case eventStreamTooLarge
        case uncommittedFrame
    }

    private struct Header: Encodable {
        private let metadata: Metadata

        private enum CodingKeys: String, CodingKey {
            case kind, schemaVersion, captureId, evidenceScope, hostProfile, source, hardwareReportSha256
            case routeSha256, workloadSha256, protocolValue = "protocol", target, clockDomains, capturePolicy
        }

        init(_ metadata: Metadata) { self.metadata = metadata }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("physicalMacFrameEvents", forKey: .kind)
            try container.encode(metadata.adaptiveCapturePolicy == nil ? 1 : 2, forKey: .schemaVersion)
            if metadata.adaptiveCapturePolicy != nil {
                try container.encode(metadata.captureID.uuidString.lowercased(), forKey: .captureId)
            }
            try container.encode(metadata.evidenceScope, forKey: .evidenceScope)
            try container.encode(metadata.hostProfile, forKey: .hostProfile)
            try container.encode(SourceValue(metadata.source), forKey: .source)
            try container.encode(metadata.hardwareReportSHA256, forKey: .hardwareReportSha256)
            try container.encode(metadata.routeSHA256, forKey: .routeSha256)
            try container.encode(metadata.workloadSHA256, forKey: .workloadSha256)
            try container.encode(ProtocolValue(), forKey: .protocolValue)
            try container.encode(ClockDomains(), forKey: .clockDomains)
            if let adaptivePolicy = metadata.adaptiveCapturePolicy {
                try container.encode(AdaptiveTargetValue(metadata.target, reconstructionMethod: adaptivePolicy.reconstructionMethod),
                                     forKey: .target)
                try container.encode(CapturePolicyValue(adaptivePolicy), forKey: .capturePolicy)
            } else {
                try container.encode(TargetValue(metadata.target), forKey: .target)
            }
        }

        private struct SourceValue: Encodable {
            let commit: String
            let buildId: String
            let binarySha256: String
            let toolchain: String

            init(_ source: Source) {
                commit = source.commit
                buildId = source.buildID
                binarySha256 = source.binarySHA256
                toolchain = source.toolchain
            }
        }

        private struct TargetValue: Encodable {
            let targetFPS: Int
            let outputMode: OutputMode
            let internalWidth: Int
            let internalHeight: Int
            let outputWidth: Int
            let outputHeight: Int

            init(_ target: Target) {
                targetFPS = target.targetFPS
                outputMode = target.outputMode
                internalWidth = target.internalWidth
                internalHeight = target.internalHeight
                outputWidth = target.outputWidth
                outputHeight = target.outputHeight
            }
        }

        private struct AdaptiveTargetValue: Encodable {
            let targetFPS: Int
            let outputMode: OutputMode
            let outputWidth: Int
            let outputHeight: Int
            let reconstructionMethod: String

            init(_ target: Target, reconstructionMethod: String) {
                targetFPS = target.targetFPS
                outputMode = target.outputMode
                outputWidth = target.outputWidth
                outputHeight = target.outputHeight
                self.reconstructionMethod = reconstructionMethod
            }
        }

        private struct CapturePolicyValue: Encodable {
            let contractVersion = 1
            let internalTiers: [TierValue]
            let minimumTierDwellSeconds: Double
            let maximumTierTransitions: Int
            let maximumVisualSamples: Int
            let maximumVisualSampleDrainSeconds: Double

            init(_ policy: AdaptiveCapturePolicy) {
                internalTiers = policy.internalTiers.map(TierValue.init)
                minimumTierDwellSeconds = policy.minimumTierDwellSeconds
                maximumTierTransitions = policy.maximumTierTransitions
                maximumVisualSamples = policy.maximumVisualSamples
                maximumVisualSampleDrainSeconds = policy.maximumVisualSampleDrainSeconds
            }
        }

        private struct TierValue: Encodable {
            let id: String
            let width: Int
            let height: Int
            let qualityRank: Int

            init(_ tier: InternalTier) {
                id = tier.id
                width = tier.width
                height = tier.height
                qualityRank = tier.qualityRank
            }
        }

        private struct ProtocolValue: Encodable {
            let warmupSeconds = 60
            let measuredSeconds = 180
        }

        private struct ClockDomains: Encodable {
            let routeElapsed = "host-monotonic-seconds-from-route-start"
            let cpu = "host-monotonic-seconds-duration-source"
            let gpu = "metal-command-buffer-gpu-seconds"
            let presentation = "host-monotonic-seconds-from-route-start"
        }
    }

    private struct RenderEvent: Encodable {
        let type = "render"
        let frameId: UInt64
        let routeFrameId: String
        let presentationToken: String
        let elapsedSeconds: Double
        let cpuStartSeconds: Double
        let cpuEndSeconds: Double
        let gpuStartSeconds: Double?
        let gpuEndSeconds: Double?
        let internalWidth: Int?
        let internalHeight: Int?
        let outputWidth: Int?
        let outputHeight: Int?
        let drawableWidth: Int
        let drawableHeight: Int
        let internalPixelSha256: String?
        let outputPixelSha256: String?

        enum CodingKeys: String, CodingKey {
            case type, frameId, routeFrameId, presentationToken, elapsedSeconds
            case cpuStartSeconds, cpuEndSeconds, gpuStartSeconds, gpuEndSeconds
            case internalWidth, internalHeight, outputWidth, outputHeight, drawableWidth, drawableHeight
            case internalPixelSha256, outputPixelSha256
        }

        init(_ frame: FrameRecord, cpuEndSeconds: Double) {
            frameId = frame.identity.frameID
            routeFrameId = NativeFrameDiagnosticCollector.routeIdentifier(frame.identity.routeFrameID)
            presentationToken = "present-\(frame.presentationToken)"
            elapsedSeconds = frame.elapsedSeconds
            cpuStartSeconds = frame.cpuStartSeconds
            self.cpuEndSeconds = cpuEndSeconds
            gpuStartSeconds = frame.gpu?.startSeconds
            gpuEndSeconds = frame.gpu?.endSeconds
            internalWidth = frame.internalWidth
            internalHeight = frame.internalHeight
            outputWidth = frame.outputWidth
            outputHeight = frame.outputHeight
            drawableWidth = frame.drawableWidth
            drawableHeight = frame.drawableHeight
            internalPixelSha256 = frame.internalPixelSHA256
            outputPixelSha256 = frame.outputPixelSHA256
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encode(frameId, forKey: .frameId)
            try container.encode(routeFrameId, forKey: .routeFrameId)
            try container.encode(presentationToken, forKey: .presentationToken)
            try container.encode(elapsedSeconds, forKey: .elapsedSeconds)
            try container.encode(cpuStartSeconds, forKey: .cpuStartSeconds)
            try container.encode(cpuEndSeconds, forKey: .cpuEndSeconds)
            try container.encode(gpuStartSeconds, forKey: .gpuStartSeconds)
            try container.encode(gpuEndSeconds, forKey: .gpuEndSeconds)
            try container.encode(internalWidth, forKey: .internalWidth)
            try container.encode(internalHeight, forKey: .internalHeight)
            try container.encode(outputWidth, forKey: .outputWidth)
            try container.encode(outputHeight, forKey: .outputHeight)
            try container.encode(drawableWidth, forKey: .drawableWidth)
            try container.encode(drawableHeight, forKey: .drawableHeight)
            try container.encode(internalPixelSha256, forKey: .internalPixelSha256)
            try container.encode(outputPixelSha256, forKey: .outputPixelSha256)
        }
    }

    private struct VisualSampleEvent: Encodable {
        let type = "visualSample"
        let captureId: String
        let sampleId: String
        let frameId: UInt64
        let routeFrameId: String
        let presentationToken: String
        let sampledAtSeconds: Double
        let internalWidth: Int
        let internalHeight: Int
        let outputWidth: Int
        let outputHeight: Int
        let internalPixelSha256: String
        let outputPixelSha256: String

        init(captureID: UUID, sample: PixelSampleRecord, frames: [FrameRecord], policy: AdaptiveCapturePolicy) {
            let frame = frames[Int(sample.identity.frameID - 1)]
            captureId = captureID.uuidString.lowercased()
            sampleId = sample.sampleID
            frameId = sample.identity.frameID
            routeFrameId = NativeFrameDiagnosticCollector.routeIdentifier(sample.identity.routeFrameID)
            presentationToken = "present-\(sample.presentationToken)"
            sampledAtSeconds = sample.sampledAtSeconds
            internalWidth = policy.internalTiers.first(where: { $0.id == frame.internalTierID })?.width ?? 0
            internalHeight = policy.internalTiers.first(where: { $0.id == frame.internalTierID })?.height ?? 0
            outputWidth = frame.outputWidth ?? 0
            outputHeight = frame.outputHeight ?? 0
            internalPixelSha256 = sample.internalPixelSHA256
            outputPixelSha256 = sample.outputPixelSHA256
        }
    }

    private struct AdaptiveRenderEvent: Encodable {
        let type = "render"
        let frameId: UInt64
        let routeFrameId: String
        let presentationToken: String
        let elapsedSeconds: Double
        let cpuStartSeconds: Double
        let cpuEndSeconds: Double
        let gpuStartSeconds: Double?
        let gpuEndSeconds: Double?
        let gpuCompletedAtRouteSeconds: Double?
        let internalWidth: Int?
        let internalHeight: Int?
        let outputWidth: Int?
        let outputHeight: Int?
        let drawableWidth: Int
        let drawableHeight: Int
        let internalPixelSha256: String?
        let outputPixelSha256: String?
        let internalTierId: String?
        let transitionReason: String?
        let outputMode: OutputMode?
        let reconstructionMethod: String?

        private enum CodingKeys: String, CodingKey {
            case type, frameId, routeFrameId, presentationToken, elapsedSeconds
            case cpuStartSeconds, cpuEndSeconds, gpuStartSeconds, gpuEndSeconds
            case gpuCompletedAtRouteSeconds
            case internalWidth, internalHeight, outputWidth, outputHeight, drawableWidth, drawableHeight
            case internalPixelSha256, outputPixelSha256, internalTierId, transitionReason, outputMode
            case reconstructionMethod
        }

        init(_ frame: FrameRecord, cpuEndSeconds: Double) {
            frameId = frame.identity.frameID
            routeFrameId = NativeFrameDiagnosticCollector.routeIdentifier(frame.identity.routeFrameID)
            presentationToken = "present-\(frame.presentationToken)"
            elapsedSeconds = frame.elapsedSeconds
            cpuStartSeconds = frame.cpuStartSeconds
            self.cpuEndSeconds = cpuEndSeconds
            gpuStartSeconds = frame.gpu?.startSeconds
            gpuEndSeconds = frame.gpu?.endSeconds
            gpuCompletedAtRouteSeconds = frame.gpu?.completedAtRouteSeconds
            internalWidth = frame.internalWidth
            internalHeight = frame.internalHeight
            outputWidth = frame.outputWidth
            outputHeight = frame.outputHeight
            drawableWidth = frame.drawableWidth
            drawableHeight = frame.drawableHeight
            internalPixelSha256 = frame.internalPixelSHA256
            outputPixelSha256 = frame.outputPixelSHA256
            internalTierId = frame.internalTierID
            transitionReason = frame.transitionReason?.rawValue
            outputMode = frame.frameOutputMode
            reconstructionMethod = frame.reconstructionMethod
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encode(frameId, forKey: .frameId)
            try container.encode(routeFrameId, forKey: .routeFrameId)
            try container.encode(presentationToken, forKey: .presentationToken)
            try container.encode(elapsedSeconds, forKey: .elapsedSeconds)
            try container.encode(cpuStartSeconds, forKey: .cpuStartSeconds)
            try container.encode(cpuEndSeconds, forKey: .cpuEndSeconds)
            try container.encode(gpuStartSeconds, forKey: .gpuStartSeconds)
            try container.encode(gpuEndSeconds, forKey: .gpuEndSeconds)
            try container.encode(gpuCompletedAtRouteSeconds, forKey: .gpuCompletedAtRouteSeconds)
            try container.encode(internalWidth, forKey: .internalWidth)
            try container.encode(internalHeight, forKey: .internalHeight)
            try container.encode(outputWidth, forKey: .outputWidth)
            try container.encode(outputHeight, forKey: .outputHeight)
            try container.encode(drawableWidth, forKey: .drawableWidth)
            try container.encode(drawableHeight, forKey: .drawableHeight)
            try container.encode(internalPixelSha256, forKey: .internalPixelSha256)
            try container.encode(outputPixelSha256, forKey: .outputPixelSha256)
            try container.encode(internalTierId, forKey: .internalTierId)
            try container.encode(transitionReason, forKey: .transitionReason)
            try container.encode(outputMode, forKey: .outputMode)
            try container.encode(reconstructionMethod, forKey: .reconstructionMethod)
        }
    }

    private struct RepeatEvent: Encodable {
        let type = "repeat"
        let frameId: UInt64
        let routeFrameId: String
        let presentationToken: String
        let elapsedSeconds: Double
        let drawableWidth: Int
        let drawableHeight: Int

        init(_ repeated: RepeatRecord) {
            frameId = repeated.identity.frameID
            routeFrameId = NativeFrameDiagnosticCollector.routeIdentifier(repeated.identity.routeFrameID)
            presentationToken = "present-\(repeated.presentationToken)"
            elapsedSeconds = repeated.elapsedSeconds
            drawableWidth = repeated.drawableWidth
            drawableHeight = repeated.drawableHeight
        }
    }

    private struct PresentedEvent: Encodable {
        let type = "presented"
        let callbackId: String
        let presentationToken: String
        let observedIndex: UInt64
        let presentedAtSeconds: Double

        init(_ callback: CallbackRecord) {
            callbackId = "callback-\(callback.callbackID)"
            presentationToken = "present-\(callback.presentationToken)"
            observedIndex = callback.observedIndex
            presentedAtSeconds = callback.presentedAtSeconds
        }
    }

    private struct SummaryEvent: Encodable {
        let type = "summary"
        let acceptedSubmissions: Int
        let renderedFrames: Int
        let presentationRequests: Int
        let callbacksReceived: Int
        let excludedSubmissions: UInt64
        let invalidTimestamps: UInt64
        let invalidPairs: UInt64
        let segmentBreaks: UInt64
        let offscreenSamples = 0
    }

    private struct AdaptiveSummaryEvent: Encodable {
        let type = "summary"
        let acceptedSubmissions: Int
        let renderedFrames: Int
        let presentationRequests: Int
        let callbacksReceived: Int
        let excludedSubmissions: UInt64
        let invalidTimestamps: UInt64
        let invalidPairs: UInt64
        let segmentBreaks: UInt64
        let offscreenSamples = 0
        let visualSamplesRecorded: Int
        let visualSampleDrainSeconds: Double
    }
}
