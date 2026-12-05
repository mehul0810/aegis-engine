import Foundation
import Metal
import QuartzCore

/// Experimental opt-in owner for route-supplied frame evidence and native Metal callbacks.
///
/// The route owner supplies every identity, timestamp, dimension, digest, and report reference.
/// This session does not open a window, render frames, read pixels, or attest that supplied
/// metadata describes a physical host. Creating no session leaves ordinary rendering unchanged.
public final class NativeFrameDiagnosticCaptureSession: @unchecked Sendable {
    public enum EvidenceScope: String, Sendable {
        case synthetic
        case physical
    }

    public enum HostProfile: String, Sendable {
        case synthetic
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

        fileprivate var collectorValue: NativeFrameDiagnosticCollector.Metadata {
            let scope: NativeFrameDiagnosticCollector.EvidenceScope = switch evidenceScope {
            case .synthetic: .synthetic
            case .physical: .physical
            }
            let profile: NativeFrameDiagnosticCollector.HostProfile = switch hostProfile {
            case .synthetic: .synthetic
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
                                       outputWidth: target.outputWidth, outputHeight: target.outputHeight))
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

    public enum InitializationError: Error, Equatable {
        case invalidRouteStartHostTime
        case invalidMetadataOrLimits
    }

    public struct Report: Sendable {
        private let value: NativeFrameDiagnosticCollector.Report

        fileprivate init(_ value: NativeFrameDiagnosticCollector.Report) {
            self.value = value
        }

        public var ledgerJSONL: Data? { value.ledgerJSONL }
        public var finalized: Bool { value.finalized }
        public var captureEvidenceComplete: Bool { value.captureEvidenceComplete }
        public var acceptedSubmissions: Int { value.acceptedSubmissions }
        public var renderedFrames: Int { value.renderedFrames }
        public var presentationRequests: Int { value.presentationRequests }
        public var callbacksReceived: Int { value.callbacksReceived }
        public var missingGPUCompletions: Int { value.missingGPUCompletions }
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

    private let collector: NativeFrameDiagnosticCollector
    // Kept module-internal for deterministic tests; hosts register callbacks through this session.
    let bridge: NativeFrameDiagnosticMetalBridge
    private let routeStartHostTime: CFTimeInterval

    /// Calls after `finish()` closes admission are counted separately from its frozen report.
    public var postCutoffRejections: UInt64 { collector.postCutoffRejections }

    /// Starts an opt-in route capture. The owner must supply the same host-time domain used by
    /// its route timestamps and `CAMetalDrawable.presentedTime`.
    public init(metadata: Metadata, routeStartHostTime: CFTimeInterval,
                maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests) throws {
        guard routeStartHostTime.isFinite, routeStartHostTime > 0 else {
            throw InitializationError.invalidRouteStartHostTime
        }
        do {
            let collector = try NativeFrameDiagnosticCollector(
                metadata: metadata.collectorValue,
                limits: .init(maximumRequests: maximumRequests)
            )
            self.collector = collector
            bridge = NativeFrameDiagnosticMetalBridge(collector: collector,
                                                       routeStartHostTime: routeStartHostTime)
        } catch {
            throw InitializationError.invalidMetadataOrLimits
        }
        self.routeStartHostTime = routeStartHostTime
    }

    /// Records only values supplied by the route. Missing dimensions or pixel digests remain
    /// missing evidence and are reported as incomplete; the session does not synthesize them.
    public func recordFreshFrame(_ input: FrameInput) -> RenderReceipt? {
        let elapsedSeconds = input.hostMonotonicSeconds - routeStartHostTime
        guard let value = collector.recordFreshRender(
            routeFrameID: input.routeFrameID, elapsedSeconds: elapsedSeconds,
            cpuStartSeconds: input.cpuStartSeconds, cpuEndSeconds: input.cpuEndSeconds,
            internalWidth: input.internalSize?.width, internalHeight: input.internalSize?.height,
            outputWidth: input.outputSize?.width, outputHeight: input.outputSize?.height,
            drawableWidth: input.drawableSize.width, drawableHeight: input.drawableSize.height,
            internalPixelSHA256: input.internalPixelSHA256, outputPixelSHA256: input.outputPixelSHA256
        ) else { return nil }
        return RenderReceipt(value: value)
    }

    /// Records a display request that reuses a previously accepted rendered frame identity.
    public func recordRepeatedFrame(_ frame: RenderReceipt, hostMonotonicSeconds: CFTimeInterval,
                                    drawableSize: Dimensions) -> PresentationReceipt? {
        let elapsedSeconds = hostMonotonicSeconds - routeStartHostTime
        guard let value = collector.recordRepeat(of: frame.value.frame, elapsedSeconds: elapsedSeconds,
                                                 drawableWidth: drawableSize.width,
                                                 drawableHeight: drawableSize.height) else { return nil }
        return PresentationReceipt(value: value)
    }

    /// Registers GPU completion and actual drawable-presentation callbacks for one fresh frame.
    /// Call before committing the command buffer and presenting the drawable.
    public func observe(_ drawable: any CAMetalDrawable, commandBuffer: any MTLCommandBuffer,
                        frame: RenderReceipt,
                        onGPUOutcome: (@Sendable (GPUOutcome) -> Void)? = nil,
                        onPresentationOutcome: (@Sendable (PresentationOutcome) -> Void)? = nil) {
        bridge.observeGPUCompletion(of: commandBuffer, for: frame.value.frame) { outcome in
            onGPUOutcome?(Self.map(outcome))
        }
        bridge.observePresentation(on: drawable, for: frame.value.presentationToken) { outcome in
            onPresentationOutcome?(Self.map(outcome))
        }
    }

    /// Registers only the actual presentation callback for content rendered in an earlier frame.
    public func observePresentation(on drawable: any CAMetalDrawable, for request: PresentationReceipt,
                                    onOutcome: (@Sendable (PresentationOutcome) -> Void)? = nil) {
        bridge.observePresentation(on: drawable, for: request.value) { outcome in
            onOutcome?(Self.map(outcome))
        }
    }

    /// Marks a pause or route interruption. The v1 ledger treats segment breaks as incomplete.
    @discardableResult
    public func recordSegmentBreak() -> Bool {
        collector.recordSegmentBreak()
    }

    /// Stops admission and finalizes the event stream. Stop producing events and drain or
    /// explicitly time out outstanding Metal callbacks before calling this method.
    public func finish() -> Report? {
        collector.finish().map(Report.init)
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
