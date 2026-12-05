import Foundation
import Metal
import QuartzCore

/// Opt-in adapter from Metal callbacks to the bounded frame evidence collector.
///
/// The route owner supplies capture-local identities and a monotonic host-time origin in the
/// same time domain as `MTLDrawable.presentedTime`. This adapter records GPU timing only from a
/// completed command buffer and presentation timing only from a drawable's presented handler.
/// Creating no adapter leaves the ordinary render path unchanged.
final class NativeFrameDiagnosticMetalBridge: @unchecked Sendable {
    enum PresentationRejection: Equatable, Sendable {
        case drawableNotPresentedOrDropped
        case invalidTimestamp
        case timestampBeforeCaptureStart
        case collectorRejected
    }

    enum PresentationOutcome: Equatable, Sendable {
        case recorded
        case rejected(PresentationRejection)
    }

    enum GPURejection: Equatable, Sendable {
        case commandBufferFailed
        case invalidTiming
        case collectorRejected
    }

    enum GPUOutcome: Equatable, Sendable {
        case recorded
        case rejected(GPURejection)
    }

    private let collector: NativeFrameDiagnosticCollector
    private let routeStartHostTime: CFTimeInterval

    init(collector: NativeFrameDiagnosticCollector, routeStartHostTime: CFTimeInterval) {
        self.collector = collector
        self.routeStartHostTime = routeStartHostTime
    }

    /// Register actual display timing for this caller-owned presentation request.
    /// Outcome callbacks run on Metal's callback queue and should remain bounded.
    func observePresentation(on drawable: any CAMetalDrawable,
                             for token: NativeFrameDiagnosticCollector.PresentationToken,
                             onOutcome: (@Sendable (PresentationOutcome) -> Void)? = nil) {
        let collector = self.collector
        let routeStartHostTime = self.routeStartHostTime
        drawable.addPresentedHandler { presentedDrawable in
            let outcome = Self.recordPresentationTime(presentedDrawable.presentedTime,
                                                       routeStartHostTime: routeStartHostTime,
                                                       token: token, collector: collector)
            onOutcome?(outcome)
        }
    }

    /// Register actual GPU execution timing for a caller-owned rendered frame.
    /// A failed command buffer remains missing GPU evidence; completion time is never substituted.
    func observeGPUCompletion(of commandBuffer: any MTLCommandBuffer,
                              for frame: NativeFrameDiagnosticCollector.FrameIdentity,
                              onOutcome: (@Sendable (GPUOutcome) -> Void)? = nil) {
        let collector = self.collector
        commandBuffer.addCompletedHandler { completedBuffer in
            let outcome = Self.recordGPUCompletion(status: completedBuffer.status,
                                                    startSeconds: completedBuffer.gpuStartTime,
                                                    endSeconds: completedBuffer.gpuEndTime,
                                                    frame: frame, collector: collector)
            onOutcome?(outcome)
        }
    }

    /// Deterministic seam for synthetic callback fixtures and route-owned adapters.
    func recordPresentationTime(_ presentedTime: CFTimeInterval,
                                for token: NativeFrameDiagnosticCollector.PresentationToken)
        -> PresentationOutcome {
        Self.recordPresentationTime(presentedTime, routeStartHostTime: routeStartHostTime,
                                    token: token, collector: collector)
    }

    /// Deterministic seam for synthetic callback fixtures and route-owned adapters.
    func recordGPUCompletion(status: MTLCommandBufferStatus, startSeconds: CFTimeInterval,
                             endSeconds: CFTimeInterval,
                             for frame: NativeFrameDiagnosticCollector.FrameIdentity) -> GPUOutcome {
        Self.recordGPUCompletion(status: status, startSeconds: startSeconds, endSeconds: endSeconds,
                                 frame: frame, collector: collector)
    }

    private static func recordPresentationTime(
        _ presentedTime: CFTimeInterval,
        routeStartHostTime: CFTimeInterval,
        token: NativeFrameDiagnosticCollector.PresentationToken,
        collector: NativeFrameDiagnosticCollector
    ) -> PresentationOutcome {
        // Metal reports zero when the drawable was not presented or its frame was dropped.
        // Leave the request without a presented event so finalization counts it as missing.
        if presentedTime == 0 {
            return .rejected(.drawableNotPresentedOrDropped)
        }

        let routeElapsed = presentedTime - routeStartHostTime
        guard presentedTime.isFinite, presentedTime > 0,
              routeStartHostTime.isFinite, routeStartHostTime > 0,
              routeElapsed.isFinite else {
            _ = collector.recordPresented(token, at: .nan)
            return .rejected(.invalidTimestamp)
        }
        guard routeElapsed >= 0 else {
            _ = collector.recordPresented(token, at: routeElapsed)
            return .rejected(.timestampBeforeCaptureStart)
        }
        guard collector.recordPresented(token, at: routeElapsed) else {
            return .rejected(.collectorRejected)
        }
        return .recorded
    }

    private static func recordGPUCompletion(
        status: MTLCommandBufferStatus,
        startSeconds: CFTimeInterval,
        endSeconds: CFTimeInterval,
        frame: NativeFrameDiagnosticCollector.FrameIdentity,
        collector: NativeFrameDiagnosticCollector
    ) -> GPUOutcome {
        guard status == .completed else {
            return .rejected(.commandBufferFailed)
        }
        guard startSeconds.isFinite, endSeconds.isFinite,
              startSeconds > 0, endSeconds > startSeconds else {
            _ = collector.recordGPUCompletion(for: frame, startSeconds: startSeconds, endSeconds: endSeconds)
            return .rejected(.invalidTiming)
        }
        guard collector.recordGPUCompletion(for: frame, startSeconds: startSeconds, endSeconds: endSeconds) else {
            return .rejected(.collectorRejected)
        }
        return .recorded
    }
}
