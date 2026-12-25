import AegisMetal
import Foundation
import Dispatch
import Metal
import QuartzCore

/// Bounded admission for host callback registration. Records are added only after the collector
/// accepts them, and finalization waits for synchronous handler installation to leave this gate.
/// Its lock is never held while Metal handlers are installed or while callbacks run.
final class NativeFrameDiagnosticCallbackAdmission: @unchecked Sendable {
    enum CloseResult: Equatable {
        case ready
        case timedOut(activeRecords: Int, activeRegistrations: Int)
        case alreadyFinalizing
        case alreadyFinalized
    }

    private let lock = NSLock()
    private let admittedCalls = DispatchGroup()
    private let callbackOutcomes = DispatchGroup()
    private var closed = false
    private var finalizationClaimed = false
    private var finalized = false
    private var activeRecords = 0
    private var activeRegistrations = 0
    private var postCutoffRejectionCount: UInt64 = 0
    private var acceptedFrames: [NativeFrameDiagnosticCollector.FrameIdentity:
                                 NativeFrameDiagnosticCollector.PresentationToken] = [:]
    private var acceptedPresentations: Set<NativeFrameDiagnosticCollector.PresentationToken> = []
    private enum CallbackState: Equatable { case pending, settled }
    private var registeredGPUFrames: [NativeFrameDiagnosticCollector.FrameIdentity: CallbackState] = [:]
    private var registeredPresentations: [NativeFrameDiagnosticCollector.PresentationToken: CallbackState] = [:]

    init(maximumRequests: Int) {
        acceptedFrames.reserveCapacity(maximumRequests)
        acceptedPresentations.reserveCapacity(maximumRequests)
        registeredGPUFrames.reserveCapacity(maximumRequests)
        registeredPresentations.reserveCapacity(maximumRequests)
    }

    deinit {
        if !finalized { releasePendingCallbacks() }
    }

    func beginRecord() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            notePostCutoffRejection()
            return false
        }
        activeRecords += 1
        admittedCalls.enter()
        return true
    }

    func beginRepeatRecord(for frame: NativeFrameDiagnosticCollector.FrameIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            notePostCutoffRejection()
            return false
        }
        guard acceptedFrames[frame] != nil else { return false }
        activeRecords += 1
        admittedCalls.enter()
        return true
    }

    func finishFreshRecord(_ receipt: NativeFrameDiagnosticCollector.RenderReceipt?) {
        lock.lock()
        if let receipt {
            acceptedFrames[receipt.frame] = receipt.presentationToken
            acceptedPresentations.insert(receipt.presentationToken)
        }
        finishRecordLocked()
        admittedCalls.leave()
        lock.unlock()
    }

    func finishRepeatRecord(_ token: NativeFrameDiagnosticCollector.PresentationToken?) {
        lock.lock()
        if let token { acceptedPresentations.insert(token) }
        finishRecordLocked()
        admittedCalls.leave()
        lock.unlock()
    }

    func finishRecord() {
        lock.lock()
        finishRecordLocked()
        admittedCalls.leave()
        lock.unlock()
    }

    func reserveFreshCallbacks(frame: NativeFrameDiagnosticCollector.FrameIdentity,
                               presentation: NativeFrameDiagnosticCollector.PresentationToken)
        -> NativeFrameDiagnosticCaptureSession.CallbackRegistrationResult {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            notePostCutoffRejection()
            return .rejected(.finalized)
        }
        guard acceptedFrames[frame] == presentation else {
            return .rejected(.unacceptedReceipt)
        }
        guard registeredGPUFrames[frame] == nil, registeredPresentations[presentation] == nil else {
            return .rejected(.alreadyRegistered)
        }
        registeredGPUFrames[frame] = .pending
        registeredPresentations[presentation] = .pending
        callbackOutcomes.enter()
        callbackOutcomes.enter()
        activeRegistrations += 1
        admittedCalls.enter()
        return .registered
    }

    func reservePresentation(_ presentation: NativeFrameDiagnosticCollector.PresentationToken)
        -> NativeFrameDiagnosticCaptureSession.CallbackRegistrationResult {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            notePostCutoffRejection()
            return .rejected(.finalized)
        }
        guard acceptedPresentations.contains(presentation) else {
            return .rejected(.unacceptedReceipt)
        }
        guard registeredPresentations[presentation] == nil else {
            return .rejected(.alreadyRegistered)
        }
        registeredPresentations[presentation] = .pending
        callbackOutcomes.enter()
        activeRegistrations += 1
        admittedCalls.enter()
        return .registered
    }

    func finishRegistration() {
        lock.lock()
        precondition(activeRegistrations > 0)
        activeRegistrations -= 1
        admittedCalls.leave()
        lock.unlock()
    }

    func settleGPU(_ frame: NativeFrameDiagnosticCollector.FrameIdentity) {
        lock.lock()
        defer { lock.unlock() }
        guard !finalized, registeredGPUFrames[frame] == .pending else { return }
        registeredGPUFrames[frame] = .settled
        callbackOutcomes.leave()
    }

    func settlePresentation(_ presentation: NativeFrameDiagnosticCollector.PresentationToken) {
        lock.lock()
        defer { lock.unlock() }
        guard !finalized, registeredPresentations[presentation] == .pending else { return }
        registeredPresentations[presentation] = .settled
        callbackOutcomes.leave()
    }

    func closeRecordAdmission() {
        lock.withLock { closed = true }
    }

    /// Stops new records and registrations. Metal outcomes can still reach the collector.
    func closeAndWaitForCallbacks(until deadline: DispatchTime) -> Bool {
        closeRecordAdmission()
        return admittedCalls.wait(timeout: deadline) == .success
            && callbackOutcomes.wait(timeout: deadline) == .success
    }

    /// Closes admission even if the bounded drain times out. Existing operations remain owners
    /// until they leave; a later call can claim finalization after they complete.
    func closeAndWait(until deadline: DispatchTime,
                      onWaiting: (() -> Void)? = nil) -> CloseResult {
        lock.lock()
        guard !finalized else {
            lock.unlock()
            return .alreadyFinalized
        }
        guard !finalizationClaimed else {
            lock.unlock()
            return .alreadyFinalizing
        }
        closed = true
        let hasAdmittedCalls = activeRecords > 0 || activeRegistrations > 0
        lock.unlock()

        if hasAdmittedCalls {
            onWaiting?()
            _ = admittedCalls.wait(timeout: deadline)
        }

        lock.lock()
        guard !finalized else {
            lock.unlock()
            return .alreadyFinalized
        }
        guard !finalizationClaimed else {
            lock.unlock()
            return .alreadyFinalizing
        }
        guard activeRecords == 0, activeRegistrations == 0 else {
            let result = CloseResult.timedOut(activeRecords: activeRecords,
                                              activeRegistrations: activeRegistrations)
            lock.unlock()
            return result
        }
        finalizationClaimed = true
        lock.unlock()
        return .ready
    }

    func markFinalized() {
        lock.lock()
        precondition(finalizationClaimed)
        finalized = true
        releasePendingCallbacks()
        lock.unlock()
    }

    private func releasePendingCallbacks() {
        // Immediate finalization or abandonment may leave handlers that Metal never invokes.
        for case .pending in registeredGPUFrames.values { callbackOutcomes.leave() }
        for case .pending in registeredPresentations.values { callbackOutcomes.leave() }
    }

    var postCutoffRejections: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return postCutoffRejectionCount
    }

    private func finishRecordLocked() {
        precondition(activeRecords > 0)
        activeRecords -= 1
    }

    private func notePostCutoffRejection() {
        if postCutoffRejectionCount < UInt64.max { postCutoffRejectionCount += 1 }
    }
}

/// Experimental opt-in owner for route-supplied frame evidence and native Metal callbacks.
///
/// The route owner supplies every identity, timestamp, dimension, digest, and report reference.
/// Only the package replay can opt into resource sampling and a direct SDR readback. The session does not
/// open a window, render frames, or attest that supplied metadata describes a physical host.
public final class NativeFrameDiagnosticCaptureSession: @unchecked Sendable {
    public enum EvidenceScope: String, Sendable {
        case synthetic
        case physical
    }

    public enum HostProfile: String, Sendable {
        case synthetic
        case currentDevice = "current_device"
        case m1Max32GB = "m1_max_32gb"
        case baseM18GB = "base_m1_8gb"
    }

    public enum OutputMode: String, Sendable {
        case native
        case reconstructed
    }

    public struct Source: Sendable {
        public let commit: String
        public let buildID: String
        public let binarySHA256: String
        public let toolchain: String

        public init(commit: String, buildID: String, binarySHA256: String, toolchain: String) {
            self.commit = commit
            self.buildID = buildID
            self.binarySHA256 = binarySHA256
            self.toolchain = toolchain
        }
    }

    public struct Target: Sendable {
        public let targetFPS: Int
        public let outputMode: OutputMode
        public let internalWidth: Int
        public let internalHeight: Int
        public let outputWidth: Int
        public let outputHeight: Int

        public init(targetFPS: Int, outputMode: OutputMode, internalWidth: Int, internalHeight: Int,
                    outputWidth: Int, outputHeight: Int) {
            self.targetFPS = targetFPS
            self.outputMode = outputMode
            self.internalWidth = internalWidth
            self.internalHeight = internalHeight
            self.outputWidth = outputWidth
            self.outputHeight = outputHeight
        }
    }

    /// Values must come from the route owner and its build and hardware reports.
    /// Digests bind those declarations into the ledger; they do not authenticate their source.
    public struct Metadata: Sendable {
        public let evidenceScope: EvidenceScope
        public let hostProfile: HostProfile
        public let source: Source
        public let hardwareReportSHA256: String
        public let routeSHA256: String
        public let workloadSHA256: String
        public let target: Target

        public init(evidenceScope: EvidenceScope, hostProfile: HostProfile, source: Source,
                    hardwareReportSHA256: String, routeSHA256: String, workloadSHA256: String,
                    target: Target) {
            self.evidenceScope = evidenceScope
            self.hostProfile = hostProfile
            self.source = source
            self.hardwareReportSHA256 = hardwareReportSHA256
            self.routeSHA256 = routeSHA256
            self.workloadSHA256 = workloadSHA256
            self.target = target
        }

        fileprivate func collectorValue(adaptive: Bool) -> NativeFrameDiagnosticCollector.Metadata {
            let scope: NativeFrameDiagnosticCollector.EvidenceScope = switch evidenceScope {
            case .synthetic: .synthetic
            case .physical: .physical
            }
            let profile: NativeFrameDiagnosticCollector.HostProfile = switch hostProfile {
            case .synthetic: .synthetic
            case .currentDevice: .currentDevice
            case .m1Max32GB: .m1Max32GB
            case .baseM18GB: .baseM18GB
            }
            let mode: NativeFrameDiagnosticCollector.OutputMode = switch target.outputMode {
            case .native: .native
            case .reconstructed: .reconstructed
            }
            return .init(evidenceScope: scope, hostProfile: profile,
                         source: .init(commit: source.commit, buildID: source.buildID,
                                       binarySHA256: source.binarySHA256, toolchain: source.toolchain),
                         hardwareReportSHA256: hardwareReportSHA256, routeSHA256: routeSHA256,
                         workloadSHA256: workloadSHA256,
                         target: .init(targetFPS: target.targetFPS, outputMode: mode,
                                       internalWidth: target.internalWidth, internalHeight: target.internalHeight,
                                       outputWidth: target.outputWidth, outputHeight: target.outputHeight),
                         adaptiveCapturePolicy: adaptive ? .init(reconstructionMethod: snapshotMethod,
                             internalTiers: NativeFrameDiagnosticCollector.InternalTier.adaptiveM1MaxTiers) : nil)
        }
    }

    public struct Dimensions: Sendable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    /// One newly rendered frame, with metadata measured by the consuming route.
    /// Pixel digests stay nil until decoded pixels have actually been read and hashed.
    public struct FrameInput: Sendable {
        public let routeFrameID: UInt64
        /// Monotonic host time in the same domain as `routeStartHostTime` and drawable presentation time.
        public let hostMonotonicSeconds: CFTimeInterval
        public let cpuStartSeconds: Double
        public let cpuEndSeconds: Double
        public let internalSize: Dimensions?
        public let outputSize: Dimensions?
        public let drawableSize: Dimensions
        public let internalPixelSHA256: String?
        public let outputPixelSHA256: String?

        public init(routeFrameID: UInt64, hostMonotonicSeconds: CFTimeInterval,
                    cpuStartSeconds: Double, cpuEndSeconds: Double,
                    internalSize: Dimensions?, outputSize: Dimensions?, drawableSize: Dimensions,
                    internalPixelSHA256: String?, outputPixelSHA256: String?) {
            self.routeFrameID = routeFrameID
            self.hostMonotonicSeconds = hostMonotonicSeconds
            self.cpuStartSeconds = cpuStartSeconds
            self.cpuEndSeconds = cpuEndSeconds
            self.internalSize = internalSize
            self.outputSize = outputSize
            self.drawableSize = drawableSize
            self.internalPixelSHA256 = internalPixelSHA256
            self.outputPixelSHA256 = outputPixelSHA256
        }
    }

    /// Opaque receipt returned only after the collector accepts a fresh render submission.
    public struct RenderReceipt: Sendable {
        let value: NativeFrameDiagnosticCollector.RenderReceipt
    }

    /// Opaque receipt for a new presentation of previously rendered frame content.
    public struct PresentationReceipt: Sendable {
        let value: NativeFrameDiagnosticCollector.PresentationToken
    }

    public enum GPURejection: Equatable, Sendable {
        case commandBufferFailed
        case invalidTiming
        case collectorRejected
    }

    public enum GPUOutcome: Equatable, Sendable {
        case recorded
        case rejected(GPURejection)
    }

    public enum PresentationRejection: Equatable, Sendable {
        case drawableNotPresentedOrDropped
        case invalidTimestamp
        case timestampBeforeCaptureStart
        case collectorRejected
    }

    public enum PresentationOutcome: Equatable, Sendable {
        case recorded
        case rejected(PresentationRejection)
    }

    public enum CallbackRegistrationRejection: Equatable, Sendable {
        case finalized
        case unacceptedReceipt
        case alreadyRegistered
    }

    public enum CallbackRegistrationResult: Equatable, Sendable {
        case registered
        case rejected(CallbackRegistrationRejection)
    }

    public enum FinalizationResult: Sendable {
        case finalized(Report)
        case timedOut(activeRecords: Int, activeRegistrations: Int)
        case alreadyFinalizing
        case alreadyFinalized
    }

    public enum InitializationError: Error, Equatable {
        case invalidRouteStartHostTime
        case invalidMetadataOrLimits
    }

    /// A single resource observation associated with a fixed ledger row.
    package struct FrameResources: Equatable, Sendable, Encodable {
        package let frameID: UInt64
        package let routeFrameID: UInt64
        package let elapsedSeconds: Double
        package let processBytes: UInt64
        package let metalBytes: Int
        package let thermalState: String
    }

    package struct ResourceWindow: Sendable {
        package let rows: [FrameResources]
        package let covered: Bool

        /// Existing resource-samples.csv format. The in-memory rows retain the frame identities.
        package var csv: Data? {
            guard covered else { return nil }
            var text = "sample_id,elapsed_seconds,process_bytes,metal_bytes,thermal_state\n"
            for (index, row) in rows.enumerated() {
                text += "\(index + 1),\(row.elapsedSeconds),\(row.processBytes),\(row.metalBytes),\(row.thermalState)\n"
            }
            return Data(text.utf8)
        }
    }

    /// Direct SDR staging counts only. Staging bytes exclude driver overhead and ledger metadata.
    package struct ReplaySample: Sendable {
        package let frameID: UInt64
        package let routeFrameID: UInt64

        package init(frameID: UInt64, routeFrameID: UInt64) {
            self.frameID = frameID
            self.routeFrameID = routeFrameID
        }
    }

    package struct PixelWindow: Sendable {
        package let sample: VisualSample?
        package let requested: Int
        package let attached: Int
        package let capacityMisses: Int
        package let peakPending: Int
        package let unfinished: Int
        package let bufferCount: Int
        package let stagingBytes: Int
        package let valid: Bool
    }

    /// Serial offscreen audit only. The sample has already consumed the warm-up inputs.
    /// Offset the host origin once for the v1 measurement window. Never scale its clock.
    @MainActor
    package final class SerialReplayCheck {
        private let session: NativeFrameDiagnosticCaptureSession
        package let measuredStart: CFTimeInterval

        package init(metadata: Metadata, expectedFrames: Int, sample: ReplaySample? = nil) throws {
            guard metadata.evidenceScope == .synthetic, metadata.hostProfile == .synthetic else {
                throw InitializationError.invalidMetadataOrLimits
            }
            measuredStart = CACurrentMediaTime()
            session = try NativeFrameDiagnosticCaptureSession(
                metadata: metadata, routeStartHostTime: measuredStart - NativeFrameDiagnosticCollector.measuredWindowStart,
                maximumRequests: expectedFrames, observingDirectSDRFrame: nil,
                samplingReplayResources: true, captureAllDirectSDRFrames: true, sample: sample)
        }

        package func submit(_ input: NativeStreetFrameInput, cpuStart: CFTimeInterval,
                            command: any MTLCommandBuffer, output: any MTLTexture) -> Bool {
            guard let step = input.routeFrameID else { return false }
            let size = Dimensions(width: output.width, height: output.height)
            _ = session.submitReplayFrame(routeFrameID: step, cpuStartSeconds: cpuStart, drawableSize: size,
                                          now: CACurrentMediaTime, register: { receipt in
                session.registerFreshCallbacks(for: receipt, installGPU: {
                    session.installGPUObservation(command, frame: receipt, output: output)
                }, installPresentation: {}) // No drawable. Leave every presentation request unanswered.
            }, commit: {
                let time = CACurrentMediaTime()
                command.commit()
                return time
            })
            command.waitUntilCompleted()
            return command.status == .completed
                && session.pixelStream?.waitForPending(until: .now() + .seconds(5)) == true
        }

        package func finish() -> FinalizationResult { session.finish() }
    }

    struct ReplayStart {
        let hostTime: CFTimeInterval
        let utc: Date

        init(host: () -> CFTimeInterval = { CACurrentMediaTime() }, wall: () -> Date = { Date() }) throws {
            let before = host()
            utc = wall()
            let after = host()
            guard before > 0, after.isFinite, after >= before, after - before <= 0.001,
                  utc.timeIntervalSince1970.isFinite else { throw InitializationError.invalidMetadataOrLimits }
            hostTime = before + (after - before) / 2
        }
    }

    private var replayStartUTC: Date?

    public struct Report: Sendable {
        let replayStartUTC: Date?
        private let value: NativeFrameDiagnosticCollector.Report
        package let frameResources: FrameResources?
        package let resourceWindow: ResourceWindow?
        package let pixelWindow: PixelWindow?
        public let visualSamples: [VisualSample]
        private let observationRequired: Bool

        fileprivate init(_ value: NativeFrameDiagnosticCollector.Report, replayStartUTC: Date?, frameResources: FrameResources?,
                         observationRequired: Bool, resourceWindow: ResourceWindow?, pixelWindow: PixelWindow?,
                         visualSamples: [VisualSample]) {
            self.replayStartUTC = replayStartUTC
            self.visualSamples = visualSamples
            self.value = value
            self.frameResources = frameResources
            self.observationRequired = observationRequired
            self.resourceWindow = resourceWindow
            self.pixelWindow = pixelWindow
        }

        public var ledgerJSONL: Data? { value.ledgerJSONL }
        /// Nil means resource sampling was disabled. False means the window was incomplete.
        public var resourceWindowCovered: Bool? { resourceWindow?.covered }
        public var resourceSampleCount: Int { resourceWindow?.rows.count ?? 0 }
        public var finalized: Bool { value.finalized }
        public var captureEvidenceComplete: Bool {
            value.captureEvidenceComplete && (!observationRequired || frameResources != nil)
                && resourceWindow?.covered != false
                && (pixelWindow.map { $0.valid && $0.attached == value.renderedFrames } ?? true)
        }
        public var acceptedSubmissions: Int { value.acceptedSubmissions }
        public var renderedFrames: Int { value.renderedFrames }
        public var presentationRequests: Int { value.presentationRequests }
        public var callbacksReceived: Int { value.callbacksReceived }
        public var missingGPUCompletions: Int { value.missingGPUCompletions }
        public var missingVisualSamples: Int { value.missingVisualSamples }
        public var invalidVisualSamples: Int { value.invalidVisualSamples }
        public var missingPixelDigests: Int { value.missingPixelDigests }
        public var missingPresentationCallbacks: Int { value.missingPresentationCallbacks }
        public var invalidFrameRecords: Int { value.invalidFrameRecords }
        public var invalidPresentationRecords: Int { value.invalidPresentationRecords }
        public var frameWindowCovered: Bool { value.frameWindowCovered }
        public var presentationWindowCovered: Bool { value.presentationWindowCovered }
        public var droppedEvents: UInt64 { value.droppedEvents }
        public var droppedSubmissions: UInt64 { value.droppedSubmissions }
        public var invalidTimestamps: UInt64 { value.invalidTimestamps }
        public var invalidPairs: UInt64 { value.invalidPairs }
        public var segmentBreaks: UInt64 { value.segmentBreaks }
        public var serializationFailed: Bool { value.serializationFailed }
    }

    public static let maximumPresentationRequests = NativeFrameDiagnosticCollector.maximumPresentationRequests
    public static let finalizationDrainLimitMilliseconds = 250

    private let collector: NativeFrameDiagnosticCollector
    let snapshotSamples: SnapshotSamples?
    private let callbackAdmission: NativeFrameDiagnosticCallbackAdmission
    // Kept module-internal for deterministic tests; hosts register callbacks through this session.
    let bridge: NativeFrameDiagnosticMetalBridge
    private let routeStartHostTime: CFTimeInterval
    private let replayTarget: Target
    private(set) var replayObserver: NativeReplayFrameObserver?
    private(set) var resourceSeries: NativeReplayResourceSeries?
    private(set) var pixelStream: NativeReplayPixelStream?
    var requiresReadableDrawable: Bool { replayObserver != nil || pixelStream != nil }

    /// Calls after `finish()` closes admission are counted separately from its frozen report.
    public var postCutoffRejections: UInt64 {
        let (total, overflow) = collector.postCutoffRejections
            .addingReportingOverflow(callbackAdmission.postCutoffRejections)
        return overflow ? UInt64.max : total
    }

    convenience init(metadata: Metadata, replayStart: ReplayStart, observingDirectSDRFrame: UInt64?,
                     samplingReplayResources: Bool, captureAllDirectSDRFrames: Bool, sample: ReplaySample?) throws {
        try self.init(metadata: metadata, routeStartHostTime: replayStart.hostTime,
                      observingDirectSDRFrame: observingDirectSDRFrame, samplingReplayResources: samplingReplayResources,
                      captureAllDirectSDRFrames: captureAllDirectSDRFrames, sample: sample)
        replayStartUTC = replayStart.utc
    }

    convenience init(metadata: Metadata, routeStartHostTime: CFTimeInterval,
                     maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests,
                     observingDirectSDRFrame: UInt64?, samplingReplayResources: Bool = false,
                     captureAllDirectSDRFrames: Bool = false, sample: ReplaySample? = nil) throws {
        try self.init(metadata: metadata, routeStartHostTime: routeStartHostTime, maximumRequests: maximumRequests)
        if let sample {
            guard captureAllDirectSDRFrames, sample.frameID > 0, sample.frameID <= UInt64(maximumRequests),
                  sample.routeFrameID > 0 else { throw InitializationError.invalidMetadataOrLimits }
        }
        if samplingReplayResources { resourceSeries = NativeReplayResourceSeries() }
        if observingDirectSDRFrame != nil || captureAllDirectSDRFrames {
            let target = metadata.target
            guard target.outputMode == .native, target.internalWidth == target.outputWidth,
                  target.internalHeight == target.outputHeight, target.outputWidth <= 3840,
                  target.outputHeight <= 2160 else { throw InitializationError.invalidMetadataOrLimits }
            if let step = observingDirectSDRFrame {
                guard step > 0, !captureAllDirectSDRFrames else { throw InitializationError.invalidMetadataOrLimits }
                replayObserver = NativeReplayFrameObserver(routeFrameID: step)
            } else {
                pixelStream = NativeReplayPixelStream(width: target.outputWidth, height: target.outputHeight,
                                                      maximumRequests: maximumRequests, sample: sample)
            }
        }
    }

    /// Starts an opt-in route capture. The owner must supply the same host-time domain used by
    /// its route timestamps and `CAMetalDrawable.presentedTime`.
    public convenience init(metadata: Metadata, routeStartHostTime: CFTimeInterval,
                maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests) throws {
        try self.init(metadata: metadata, routeStartHostTime: routeStartHostTime,
                      maximumRequests: maximumRequests, adaptive: false)
    }

    private static let snapshotMethod = "metalfx-spatial"

    init(metadata: Metadata, routeStartHostTime: CFTimeInterval, maximumRequests: Int,
         adaptive: Bool, captureVisualSamples: Bool = false, captureResources: Bool = false) throws {
        if adaptive && captureResources { resourceSeries = NativeReplayResourceSeries() }
        snapshotSamples = adaptive && captureVisualSamples ? SnapshotSamples() : nil
        guard routeStartHostTime.isFinite, routeStartHostTime > 0 else {
            throw InitializationError.invalidRouteStartHostTime
        }
        do {
            let collector = try NativeFrameDiagnosticCollector(
                metadata: metadata.collectorValue(adaptive: adaptive),
                limits: .init(maximumRequests: maximumRequests)
            )
            let admission = NativeFrameDiagnosticCallbackAdmission(maximumRequests: maximumRequests)
            self.collector = collector
            callbackAdmission = admission
            bridge = NativeFrameDiagnosticMetalBridge(collector: collector, routeStartHostTime: routeStartHostTime,
                                                       callbackAdmission: admission)
        } catch {
            throw InitializationError.invalidMetadataOrLimits
        }
        self.routeStartHostTime = routeStartHostTime
        replayTarget = metadata.target
    }

    // Keep the registration open across present and submit. The renderer only
    // permits GPU completion handlers after commit, even for fast completions.
    struct SnapshotObservation: Sendable {
        let session: NativeFrameDiagnosticCaptureSession
        let receipt: NativeFrameDiagnosticCollector.RenderReceipt

        func sampleResources(device: any MTLDevice) {
            session.resourceSeries?.record(receipt) { .sample(frame: receipt.frame, device: device) }
        }

        func observe(_ drawable: any CAMetalDrawable) {
            session.bridge.observePresentation(on: drawable, for: receipt.presentationToken)
        }

        func complete(_ status: MTLCommandBufferStatus, start: Double, end: Double, at now: Double) {
            _ = session.bridge.recordGPUCompletion(status: status, startSeconds: start, endSeconds: end,
                                                    for: receipt.frame, completedAtHostTime: now)
        }

        func finish(committedAt: Double?, handlerInstalled: Bool) {
            let admission = session.callbackAdmission
            defer { admission.finishRegistration() }
            if !handlerInstalled { admission.settleGPU(receipt.frame) }
            if committedAt == nil { admission.settlePresentation(receipt.presentationToken) }
            _ = session.collector.resolveFreshRender(receipt.frame,
                outcome: committedAt.map { .committed(cpuEndSeconds: $0) } ?? .aborted)
        }
    }

    func beginSnapshot(routeFrameID: UInt64, decision: AdaptiveSceneResolution.Decision,
                       drawableSize: SIMD2<Int>, cpuStart: Double, requestedAt: Double) -> SnapshotObservation? {
        let elapsed = requestedAt - routeStartHostTime
        guard NativeFrameDiagnosticCollector.validRouteTime(elapsed),
              callbackAdmission.beginRecord() else { return nil }
        // A retained tier is playable, but a failed replacement interrupts qualification.
        if decision.rejectedReplacement != nil { collector.recordSegmentBreak() }
        let receipt = collector.recordFreshRender(routeFrameID: routeFrameID, elapsedSeconds: elapsed,
            cpuStartSeconds: cpuStart > 0 && cpuStart <= requestedAt ? cpuStart : .nan, cpuEndSeconds: nil,
            internalWidth: decision.input.x, internalHeight: decision.input.y,
            outputWidth: decision.output.x, outputHeight: decision.output.y,
            drawableWidth: drawableSize.x, drawableHeight: drawableSize.y,
            internalPixelSHA256: nil, outputPixelSHA256: nil,
            outputMode: decision.mode == .spatial ? .reconstructed : .native,
            reconstructionMethod: Self.snapshotMethod, deriveSnapshotTier: true)
        callbackAdmission.finishFreshRecord(receipt)
        guard let receipt else { return nil }
        guard callbackAdmission.reserveFreshCallbacks(frame: receipt.frame,
            presentation: receipt.presentationToken) == .registered else {
            _ = resolveFreshFrame(RenderReceipt(value: receipt), outcome: .aborted)
            return nil
        }
        return SnapshotObservation(session: self, receipt: receipt)
    }

    /// Records only values supplied by the route. Missing dimensions or pixel digests remain
    /// missing evidence and are reported as incomplete; the session does not synthesize them.
    public func recordFreshFrame(_ input: FrameInput) -> RenderReceipt? {
        admitFreshFrame(routeFrameID: input.routeFrameID, hostMonotonicSeconds: input.hostMonotonicSeconds,
                        cpuStartSeconds: input.cpuStartSeconds, cpuEndSeconds: input.cpuEndSeconds,
                        internalSize: input.internalSize, outputSize: input.outputSize, drawableSize: input.drawableSize,
                        internalPixelSHA256: input.internalPixelSHA256, outputPixelSHA256: input.outputPixelSHA256)
    }

    /// With no CPU end, reserves a receipt that can register callbacks before the caller commits.
    /// The caller then resolves the same receipt with the measured end time or an abort.
    func admitFreshFrame(routeFrameID: UInt64, hostMonotonicSeconds: CFTimeInterval,
                         cpuStartSeconds: Double, cpuEndSeconds: Double? = nil,
                         internalSize: Dimensions?, outputSize: Dimensions?, drawableSize: Dimensions,
                         internalPixelSHA256: String?, outputPixelSHA256: String?) -> RenderReceipt? {
        guard callbackAdmission.beginRecord() else { return nil }
        let elapsedSeconds = hostMonotonicSeconds - routeStartHostTime
        let value = collector.recordFreshRender(
            routeFrameID: routeFrameID, elapsedSeconds: elapsedSeconds,
            cpuStartSeconds: cpuStartSeconds, cpuEndSeconds: cpuEndSeconds,
            internalWidth: internalSize?.width, internalHeight: internalSize?.height,
            outputWidth: outputSize?.width, outputHeight: outputSize?.height,
            drawableWidth: drawableSize.width, drawableHeight: drawableSize.height,
            internalPixelSHA256: internalPixelSHA256, outputPixelSHA256: outputPixelSHA256
        )
        let receipt = value.map(RenderReceipt.init)
        callbackAdmission.finishFreshRecord(value)
        return receipt
    }

    func resolveFreshFrame(_ receipt: RenderReceipt, outcome: NativeFrameDiagnosticCollector.SubmissionOutcome) -> Bool {
        guard callbackAdmission.beginRecord() else { return false }
        defer { callbackAdmission.finishRecord() }
        return collector.resolveFreshRender(receipt.value.frame, outcome: outcome)
    }

    /// Used at the native `.scene` submission boundary after the render is ready to commit.
    /// Capture failures leave the submission to its owner and cannot prevent it from committing.
    @MainActor
    func submitReplayFrame(routeFrameID: UInt64?, cpuStartSeconds: CFTimeInterval, drawableSize: Dimensions,
                           schedule: NativeReplayDrawDiagnostics? = nil,
                           now: () -> CFTimeInterval, register: (RenderReceipt) -> CallbackRegistrationResult,
                           commit: () -> CFTimeInterval) -> CFTimeInterval {
        guard let routeFrameID else { return commit() }
        let requestedAt = now()
        guard NativeFrameDiagnosticCollector.validRouteTime(requestedAt - routeStartHostTime),
              let receipt = admitFreshFrame(routeFrameID: routeFrameID, hostMonotonicSeconds: requestedAt,
                                            cpuStartSeconds: cpuStartSeconds, internalSize: drawableSize,
                                            outputSize: drawableSize, drawableSize: drawableSize,
                                            internalPixelSHA256: nil, outputPixelSHA256: nil) else {
            return commit()
        }
        let frame = receipt.value.frame
        if let schedule, !schedule.accepts(frameID: frame.frameID, routeFrameID: frame.routeFrameID) {
            recordSegmentBreak()
        }
        guard register(receipt) == .registered else {
            _ = resolveFreshFrame(receipt, outcome: .aborted)
            return commit()
        }
        let commitStartedAt = commit()
        _ = resolveFreshFrame(receipt, outcome: .committed(cpuEndSeconds: now()))
        return commitStartedAt
    }

    /// Records a display request that reuses a previously accepted rendered frame identity.
    public func recordRepeatedFrame(_ frame: RenderReceipt, hostMonotonicSeconds: CFTimeInterval,
                                    drawableSize: Dimensions) -> PresentationReceipt? {
        guard callbackAdmission.beginRepeatRecord(for: frame.value.frame) else { return nil }
        let elapsedSeconds = hostMonotonicSeconds - routeStartHostTime
        let value = collector.recordRepeat(of: frame.value.frame, elapsedSeconds: elapsedSeconds,
                                           drawableWidth: drawableSize.width,
                                           drawableHeight: drawableSize.height)
        let receipt = value.map(PresentationReceipt.init)
        callbackAdmission.finishRepeatRecord(value)
        return receipt
    }

    /// Registers GPU completion and actual drawable-presentation callbacks for one fresh frame.
    /// Call before committing the command buffer and presenting the drawable. A foreign,
    /// repeated, or finalized receipt is rejected before either Metal handler is installed.
    @discardableResult
    public func observe(_ drawable: any CAMetalDrawable, commandBuffer: any MTLCommandBuffer,
                        frame: RenderReceipt,
                        onGPUOutcome: (@Sendable (GPUOutcome) -> Void)? = nil,
                        onPresentationOutcome: (@Sendable (PresentationOutcome) -> Void)? = nil)
        -> CallbackRegistrationResult {
        registerFreshCallbacks(for: frame, installGPU: {
            installGPUObservation(commandBuffer, frame: frame, output: drawable.texture, onOutcome: onGPUOutcome)
        }, installPresentation: { [bridge] in
            bridge.observePresentation(on: drawable, for: frame.value.presentationToken) { outcome in
                onPresentationOutcome?(Self.map(outcome))
            }
        })
    }

    /// Resolve the texture only for requested readbacks on the command supplying GPU timing.
    func installGPUObservation(_ command: any MTLCommandBuffer, frame: RenderReceipt,
                               output: @autoclosure () -> any MTLTexture,
                               onOutcome: (@Sendable (GPUOutcome) -> Void)? = nil) {
        var staged: NativeReplayResourceReading?
        if let replayObserver, replayObserver.routeFrameID == frame.value.frame.routeFrameID {
            staged = replayObserver.stage(frame: frame.value.frame, output: output(), command: command)
        }
        let stream = pixelStream
        let ticket = stream?.stage(frame: frame.value.frame, output: output(), command: command)
        resourceSeries?.record(frame.value) {
            staged ?? .sample(frame: frame.value.frame, device: command.device)
        }
        bridge.observeGPUCompletion(of: command, for: frame.value.frame) { outcome in
            if let ticket { stream?.complete(ticket, for: frame.value.frame, outcome: outcome) }
            onOutcome?(Self.map(outcome))
        }
    }

    /// Registers only the actual presentation callback for content rendered in an earlier frame.
    /// Call before presenting the drawable; each accepted repeat receipt can be registered once.
    @discardableResult
    public func observePresentation(on drawable: any CAMetalDrawable, for request: PresentationReceipt,
                                    onOutcome: (@Sendable (PresentationOutcome) -> Void)? = nil)
        -> CallbackRegistrationResult {
        registerPresentationCallback(for: request, install: { [bridge] in
            bridge.observePresentation(on: drawable, for: request.value) { outcome in
                onOutcome?(Self.map(outcome))
            }
        })
    }

    /// Test seam used by the native entry points above; installation closures run without the
    /// admission condition held, after a fresh accepted receipt has been reserved exactly once.
    func registerFreshCallbacks(for frame: RenderReceipt, installGPU: () -> Void,
                                installPresentation: () -> Void) -> CallbackRegistrationResult {
        let result = callbackAdmission.reserveFreshCallbacks(frame: frame.value.frame,
                                                              presentation: frame.value.presentationToken)
        guard result == .registered else { return result }
        defer { callbackAdmission.finishRegistration() }
        installGPU()
        installPresentation()
        return .registered
    }

    /// Test seam for the repeated-frame presentation registration path.
    func registerPresentationCallback(for request: PresentationReceipt,
                                      install: () -> Void) -> CallbackRegistrationResult {
        let result = callbackAdmission.reservePresentation(request.value)
        guard result == .registered else { return result }
        defer { callbackAdmission.finishRegistration() }
        install()
        return .registered
    }

    /// MetalKit can report a different pixel extent and restore it between two submitted frames.
    /// Ignore setup and warm-up, but retain the interruption even if the next drawable matches.
    func recordReplayDrawableSize(_ size: CGSize, atHostTime now: CFTimeInterval) {
        guard size.width != CGFloat(replayTarget.outputWidth) || size.height != CGFloat(replayTarget.outputHeight)
        else { return }
        recordMeasuredInterruption(atHostTime: now)
    }

    func recordMeasuredInterruption(atHostTime now: CFTimeInterval) {
        guard NativeFrameDiagnosticCollector.validRouteTime(now - routeStartHostTime) else { return }
        recordSegmentBreak()
    }

    /// Marks a pause or route interruption. The v1 ledger treats segment breaks as incomplete.
    @discardableResult
    public func recordSegmentBreak() -> Bool {
        guard callbackAdmission.beginRecord() else { return false }
        defer { callbackAdmission.finishRecord() }
        return collector.recordSegmentBreak()
    }

    /// Closes admission and allows up to 250 milliseconds for already-admitted synchronous
    /// record and callback-registration calls to leave. A timeout returns no report and keeps
    /// admission closed; call again after those operations finish. Asynchronous Metal outcomes
    /// not recorded before finalization remain missing evidence.
    public func finish() -> FinalizationResult {
        finish(by: .now() + .milliseconds(Self.finalizationDrainLimitMilliseconds))
    }

    /// Stops new host records and registrations while letting admitted Metal callbacks finish.
    func closeReplayAdmission() {
        callbackAdmission.closeRecordAdmission()
    }

    func remainingReplaySeconds(atHostTime now: CFTimeInterval) -> TimeInterval? {
        let elapsed = now - routeStartHostTime
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        return max(0, NativeFrameDiagnosticCollector.measuredWindowEnd - elapsed)
    }

    func makeReplayDrawDiagnostics(inputCount: Int) -> NativeReplayDrawDiagnostics? {
        .init(routeStartHostTime: routeStartHostTime, stepsPerSecond: replayTarget.targetFPS, inputCount: inputCount)
    }

    /// After stopping the native host's submissions, give registered Metal callbacks until the
    /// caller's deadline to settle. A nil result keeps the input closed and allows a later retry.
    /// A finalized report can still be incomplete when a drawable was dropped or evidence is missing.
    func finishAfterCallbacks(by deadline: DispatchTime) async -> FinalizationResult? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                guard callbackAdmission.closeAndWaitForCallbacks(until: deadline) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: finish(by: deadline, drained: true))
            }
        }
    }

    /// Monotonic-deadline seam for deterministic closeout tests.
    func finish(by deadline: DispatchTime, drained: Bool = false) -> FinalizationResult {
        switch callbackAdmission.closeAndWait(until: deadline) {
        case .timedOut(let records, let registrations):
            return .timedOut(activeRecords: records, activeRegistrations: registrations)
        case .alreadyFinalizing:
            return .alreadyFinalizing
        case .alreadyFinalized:
            return .alreadyFinalized
        case .ready:
            let samples = snapshotSamples?.finish(collector: collector, routeStart: routeStartHostTime,
                                                  deadline: deadline, drained: drained) ?? []
            let pixels = pixelStream?.finish(collector: collector, by: deadline)
            let resources = replayObserver?.finish(collector: collector, routeStart: routeStartHostTime)
            let window = resourceSeries?.finish(collector: collector, routeStart: routeStartHostTime)
            guard let value = collector.finish() else {
                callbackAdmission.markFinalized()
                return .alreadyFinalized
            }
            callbackAdmission.markFinalized()
            return .finalized(Report(value, replayStartUTC: replayStartUTC, frameResources: resources, observationRequired: replayObserver != nil,
                                     resourceWindow: window, pixelWindow: pixels,
                                     visualSamples: pixels?.sample.map { [$0] } ?? samples))
        }
    }

    private static func map(_ outcome: NativeFrameDiagnosticMetalBridge.GPUOutcome) -> GPUOutcome {
        switch outcome {
        case .recorded: .recorded
        case .rejected(.commandBufferFailed): .rejected(.commandBufferFailed)
        case .rejected(.invalidTiming): .rejected(.invalidTiming)
        case .rejected(.collectorRejected): .rejected(.collectorRejected)
        }
    }

    private static func map(_ outcome: NativeFrameDiagnosticMetalBridge.PresentationOutcome)
        -> PresentationOutcome {
        switch outcome {
        case .recorded: .recorded
        case .rejected(.drawableNotPresentedOrDropped): .rejected(.drawableNotPresentedOrDropped)
        case .rejected(.invalidTimestamp): .rejected(.invalidTimestamp)
        case .rejected(.timestampBeforeCaptureStart): .rejected(.timestampBeforeCaptureStart)
        case .rejected(.collectorRejected): .rejected(.collectorRejected)
        }
    }
}
