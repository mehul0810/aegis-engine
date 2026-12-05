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
    static let maximumPresentationRequests = 50_000
    private static let maximumEventBytes = 64 * 1024 * 1024
    private static let measuredWindowStart = 60.0
    private static let measuredWindowEnd = 240.0

    enum EvidenceScope: String, Codable, Sendable {
        case synthetic
        case physical
    }

    enum HostProfile: String, Codable, Sendable {
        case synthetic
        case m1Max32GB = "m1_max_32gb"
        case baseM18GB = "base_m1_8gb"
    }

    enum OutputMode: String, Codable, Sendable {
        case native
        case reconstructed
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
        let evidenceScope: EvidenceScope
        let hostProfile: HostProfile
        let source: Source
        let hardwareReportSHA256: String
        let routeSHA256: String
        let workloadSHA256: String
        let target: Target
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
    }

    struct RenderReceipt: Sendable {
        let frame: FrameIdentity
        let presentationToken: PresentationToken
    }

    struct Report: Sendable {
        /// Version 1 JSONL accepted by `produce-physical-mac-frame-ledger.py`.
        let ledgerJSONL: Data?
        let finalized: Bool
        let acceptedSubmissions: Int
        let renderedFrames: Int
        let presentationRequests: Int
        let callbacksReceived: Int
        let missingGPUCompletions: Int
        let missingPixelDigests: Int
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

        /// True only when the retained source events are sufficient for a complete capture.
        /// The downstream ledger producer remains the authority for joined-frame consistency.
        var captureEvidenceComplete: Bool {
            finalized && ledgerJSONL != nil && droppedEvents == 0 && invalidTimestamps == 0
                && invalidPairs == 0 && segmentBreaks == 0 && missingGPUCompletions == 0
                && missingPixelDigests == 0 && missingPresentationCallbacks == 0
                && invalidFrameRecords == 0 && invalidPresentationRecords == 0
                && frameWindowCovered && presentationWindowCovered
                && callbacksReceived == presentationRequests
        }
    }

    private struct GPUSample {
        let startSeconds: Double
        let endSeconds: Double
    }

    private struct FrameRecord {
        let identity: FrameIdentity
        let presentationToken: UInt64
        let elapsedSeconds: Double
        let cpuStartSeconds: Double
        let cpuEndSeconds: Double
        var gpu: GPUSample?
        let internalWidth: Int?
        let internalHeight: Int?
        let outputWidth: Int?
        let outputHeight: Int?
        let drawableWidth: Int
        let drawableHeight: Int
        let internalPixelSHA256: String?
        let outputPixelSHA256: String?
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

    private let metadata: Metadata
    private let limits: Limits
    private let captureID = UUID()
    private let admissionGate = NativeFrameDiagnosticAdmissionGate()
    private let lock = NSLock()
    private var invalidTimestampCount: Int64 = 0
    private var invalidPairCount: Int64 = 0
    private var frames: [FrameRecord] = []
    private var repeats: [RepeatRecord] = []
    private var callbacks: [CallbackRecord] = []
    private var segmentBreakCount: UInt64 = 0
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
    /// Route time is host-monotonic seconds from route start. CPU values come from the host CPU
    /// timing source; pixel digests cover decoded pixels, or are nil until actually measured.
    func recordFreshRender(routeFrameID: UInt64, elapsedSeconds: Double,
                           cpuStartSeconds: Double, cpuEndSeconds: Double,
                           internalWidth: Int?, internalHeight: Int?,
                           outputWidth: Int?, outputHeight: Int?,
                           drawableWidth: Int, drawableHeight: Int,
                           internalPixelSHA256: String?, outputPixelSHA256: String?) -> RenderReceipt? {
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
        guard Self.validPair(cpuStartSeconds, cpuEndSeconds),
              Self.validDimension(internalWidth), Self.validDimension(internalHeight),
              Self.validDimension(outputWidth), Self.validDimension(outputHeight),
              drawableWidth > 0, drawableHeight > 0,
              Self.validPixelDigest(internalPixelSHA256), Self.validPixelDigest(outputPixelSHA256) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop(submission: true)
            return nil
        }
        guard frames.count + repeats.count < limits.maximumRequests else {
            noteDrop(submission: true)
            return nil
        }

        let frameID = UInt64(frames.count + 1)
        let tokenValue = UInt64(frames.count + repeats.count + 1)
        let identity = FrameIdentity(captureID: captureID, frameID: frameID, routeFrameID: routeFrameID)
        frames.append(FrameRecord(identity: identity, presentationToken: tokenValue,
                                  elapsedSeconds: elapsedSeconds, cpuStartSeconds: cpuStartSeconds,
                                  cpuEndSeconds: cpuEndSeconds, gpu: nil,
                                  internalWidth: internalWidth, internalHeight: internalHeight,
                                  outputWidth: outputWidth, outputHeight: outputHeight,
                                  drawableWidth: drawableWidth, drawableHeight: drawableHeight,
                                  internalPixelSHA256: internalPixelSHA256,
                                  outputPixelSHA256: outputPixelSHA256))
        return RenderReceipt(frame: identity,
                             presentationToken: PresentationToken(captureID: captureID, value: tokenValue))
    }

    /// Associates an actual command-buffer GPU timing pair with a submitted frame. Missing GPU
    /// timing is left absent; this collector never substitutes CPU time or completion time.
    @discardableResult
    func recordGPUCompletion(for frame: FrameIdentity, startSeconds: Double, endSeconds: Double) -> Bool {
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
        guard Self.validPair(startSeconds, endSeconds), startSeconds > 0 else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        let index = Int(frame.frameID - 1)
        guard frames[index].gpu == nil else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        frames[index].gpu = GPUSample(startSeconds: startSeconds, endSeconds: endSeconds)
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
        return PresentationToken(captureID: captureID, value: tokenValue)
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
              token.value <= UInt64(frames.count + repeats.count) else {
            OSAtomicIncrement64Barrier(&invalidPairCount)
            noteDrop()
            return false
        }
        guard Self.validRouteTime(presentedAtSeconds) else {
            OSAtomicIncrement64Barrier(&invalidTimestampCount)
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
        let frames = self.frames
        let repeats = self.repeats
        let callbacks = self.callbacks
        let segmentBreaks = segmentBreakCount
        let dropped = lossSnapshot.events
        let droppedSubmissions = lossSnapshot.submissions
        let invalidTimestamps = UInt64(max(0, OSAtomicAdd64Barrier(0, &invalidTimestampCount)))
        let invalidPairs = UInt64(max(0, OSAtomicAdd64Barrier(0, &invalidPairCount)))
        lock.unlock()

        let missingGPU = frames.lazy.filter { $0.gpu == nil }.count
        let missingPixelDigests = frames.lazy.filter {
            $0.internalPixelSHA256 == nil || $0.outputPixelSHA256 == nil
        }.count
        let requestCount = frames.count + repeats.count
        let joinedTokens = Set(callbacks.map(\.presentationToken))
        let missingCallbacks = max(0, requestCount - joinedTokens.count)
        let invalidFrames = Self.invalidFrameCount(frames, target: metadata.target)
        let frameWindowCovered = Self.coversMeasuredWindow(frames.map(\.elapsedSeconds))
        let requestByToken = Self.requestsByToken(frames: frames, repeats: repeats)
        let invalidPresentations = Self.invalidPresentationCount(callbacks, requests: requestByToken,
                                                                 target: metadata.target)
        let presentationWindowCovered = Self.coversMeasuredWindow(
            callbacks.filter { requestByToken[$0.presentationToken] != nil }
                .map(\.presentedAtSeconds)
        )
        let encoded: Data?
        do {
            encoded = try Self.encodeLedger(metadata: metadata, frames: frames, repeats: repeats,
                                            callbacks: callbacks, segmentBreaks: segmentBreaks,
                                            droppedEvents: dropped, invalidTimestamps: invalidTimestamps,
                                            invalidPairs: invalidPairs)
        } catch {
            encoded = nil
        }
        return Report(ledgerJSONL: encoded, finalized: true,
                      acceptedSubmissions: requestCount, renderedFrames: frames.count,
                      presentationRequests: requestCount, callbacksReceived: callbacks.count,
                      missingGPUCompletions: missingGPU,
                      missingPixelDigests: missingPixelDigests,
                      missingPresentationCallbacks: missingCallbacks,
                      invalidFrameRecords: invalidFrames,
                      invalidPresentationRecords: invalidPresentations,
                      frameWindowCovered: frameWindowCovered,
                      presentationWindowCovered: presentationWindowCovered,
                      droppedEvents: dropped, droppedSubmissions: droppedSubmissions,
                      invalidTimestamps: invalidTimestamps, invalidPairs: invalidPairs,
                      segmentBreaks: segmentBreaks, serializationFailed: encoded == nil)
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
        case .m1Max32GB:
            physicalPairIsValid = metadata.evidenceScope == .physical
                && target.targetFPS == 60 && target.outputMode == .native
                && (target.internalWidth, target.internalHeight, target.outputWidth, target.outputHeight)
                    == (3840, 2160, 3840, 2160)
        case .baseM18GB:
            physicalPairIsValid = metadata.evidenceScope == .physical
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

    private static func validRouteTime(_ value: Double) -> Bool {
        value.isFinite && value >= measuredWindowStart && value <= measuredWindowEnd
    }

    private static func validPair(_ start: Double, _ end: Double) -> Bool {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return false }
        let milliseconds = (end - start) * 1_000
        return milliseconds.isFinite && milliseconds > 0
    }

    private static func coversMeasuredWindow(_ values: [Double]) -> Bool {
        guard let first = values.min(), let last = values.max() else { return false }
        return first <= measuredWindowStart + 1 && last >= measuredWindowEnd - 1
    }

    private static func invalidFrameCount(_ frames: [FrameRecord], target: Target) -> Int {
        var invalid = 0
        var previousElapsed: Double?
        for frame in frames {
            if let previousElapsed, frame.elapsedSeconds <= previousElapsed { invalid += 1 }
            previousElapsed = frame.elapsedSeconds
            if frame.internalWidth != target.internalWidth || frame.internalHeight != target.internalHeight
                || frame.outputWidth != target.outputWidth || frame.outputHeight != target.outputHeight
                || frame.drawableWidth != target.outputWidth || frame.drawableHeight != target.outputHeight {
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

    private static func encodeLedger(metadata: Metadata, frames: [FrameRecord], repeats: [RepeatRecord],
                                     callbacks: [CallbackRecord], segmentBreaks: UInt64,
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
            try appendLine(RenderEvent(frame))
        }
        for repeated in repeats {
            try appendLine(RepeatEvent(repeated))
        }
        for callback in callbacks {
            try appendLine(PresentedEvent(callback))
        }
        // The existing v1 ledger has no generic dropped-event counter. Use its conservative
        // incompleteness sentinel for any collector loss; Report retains the exact drop count.
        let excluded = droppedEvents == 0 ? UInt64(0) : max(1, droppedEvents)
        try appendLine(SummaryEvent(acceptedSubmissions: frames.count + repeats.count,
                                    renderedFrames: frames.count,
                                    presentationRequests: frames.count + repeats.count,
                                    callbacksReceived: callbacks.count,
                                    excludedSubmissions: excluded,
                                    invalidTimestamps: invalidTimestamps,
                                    invalidPairs: invalidPairs,
                                    segmentBreaks: segmentBreaks))
        return output
    }

    private enum EncodingError: Error {
        case eventStreamTooLarge
    }

    private struct Header: Encodable {
        let kind = "physicalMacFrameEvents"
        let schemaVersion = 1
        private let evidenceScope: EvidenceScope
        private let hostProfile: HostProfile
        private let source: SourceValue
        private let hardwareReportSha256: String
        private let routeSha256: String
        private let workloadSha256: String
        private let protocolValue: ProtocolValue
        private let target: TargetValue
        private let clockDomains: ClockDomains

        private enum CodingKeys: String, CodingKey {
            case kind, schemaVersion, evidenceScope, hostProfile, source
            case hardwareReportSha256, routeSha256, workloadSha256
            case protocolValue = "protocol"
            case target, clockDomains
        }

        init(_ metadata: Metadata) {
            evidenceScope = metadata.evidenceScope
            hostProfile = metadata.hostProfile
            source = SourceValue(metadata.source)
            hardwareReportSha256 = metadata.hardwareReportSHA256
            routeSha256 = metadata.routeSHA256
            workloadSha256 = metadata.workloadSHA256
            target = TargetValue(metadata.target)
            protocolValue = ProtocolValue()
            clockDomains = ClockDomains()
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

        init(_ frame: FrameRecord) {
            frameId = frame.identity.frameID
            routeFrameId = "route-\(frame.identity.routeFrameID)"
            presentationToken = "present-\(frame.presentationToken)"
            elapsedSeconds = frame.elapsedSeconds
            cpuStartSeconds = frame.cpuStartSeconds
            cpuEndSeconds = frame.cpuEndSeconds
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
            routeFrameId = "route-\(repeated.identity.routeFrameID)"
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
}
