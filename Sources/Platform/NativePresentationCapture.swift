import Foundation
import Metal
import QuartzCore

/// An opt-in, bounded capture for a native Metal window. Create it before the first frame
/// and finish it before releasing the renderer. The host owns the window and submission.
@MainActor
public final class NativePresentationCapture {
    public struct Report: Sendable {
        public let summary: String
        /// True when every recorded submission produced a valid presentation at the same size
        /// and the interval sequence contains no pauses, exclusions or invalid pairs.
        public let isCompleteAtFixedSize: Bool
        fileprivate let intervals: [Double]

        public var intervalCount: Int { intervals.count }

        /// Write one interval in milliseconds per line and refuse to overwrite a file.
        public func writeIntervals(to url: URL) throws {
            let locale = Locale(identifier: "en_US_POSIX")
            let text = intervals.map { String(format: "%.17f\n", locale: locale, $0) }.joined()
            try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        }
    }

    private let device: any MTLDevice
    private let intervals = PresentationIntervals()
    private var resources = PresentationResourceSamples()

    /// Maximum submissions retained by one capture.
    public static let maximumSubmissions = PresentationIntervals.limit

    /// Outstanding callbacks for the accepted submissions. Stop observing new drawables
    /// before polling this value, and set a deadline in case the compositor drops a frame.
    public var pendingCallbacks: Int { intervals.pendingCallbacks }

    public init(device: any MTLDevice) {
        self.device = device
        sampleResources()
    }

    /// Observe a drawable immediately before presenting it. After resuming a paused
    /// window, mark its first submission so the capture excludes the time spent paused.
    public func observe(_ drawable: any CAMetalDrawable, startsSegment: Bool = false) {
        observe(drawable, startsSegment: startsSegment, renderPath: .currentOnly)
    }

    func observe(_ drawable: any CAMetalDrawable, startsSegment: Bool = false,
                 renderPath: PresentationIntervals.RenderPath) {
        guard let index = intervals.submit(startsSegment: startsSegment) else { return }
        let width = drawable.texture.width
        let height = drawable.texture.height
        sampleResources()
        let intervals = self.intervals
        drawable.addPresentedHandler { drawable in
            intervals.presented(drawable.presentedTime, at: index, width: width, height: height,
                                renderPath: renderPath)
        }
    }

    /// Bind one caller-owned frame receipt to the actual GPU and drawable callbacks, then retain
    /// the existing interval diagnostic. Route metadata and frame identity remain caller-owned.
    func observe(_ drawable: any CAMetalDrawable,
                 submission: NativeFrameDiagnosticCollector.RenderReceipt,
                 commandBuffer: any MTLCommandBuffer,
                 using bridge: NativeFrameDiagnosticMetalBridge,
                 startsSegment: Bool = false,
                 renderPath: PresentationIntervals.RenderPath = .currentOnly,
                 onGPUOutcome: (@Sendable (NativeFrameDiagnosticMetalBridge.GPUOutcome) -> Void)? = nil,
                 onPresentationOutcome: (@Sendable (NativeFrameDiagnosticMetalBridge.PresentationOutcome) -> Void)? = nil) {
        bridge.observeGPUCompletion(of: commandBuffer, for: submission.frame, onOutcome: onGPUOutcome)
        bridge.observePresentation(on: drawable, for: submission.presentationToken,
                                   onOutcome: onPresentationOutcome)
        observe(drawable, startsSegment: startsSegment, renderPath: renderPath)
    }

    /// Freeze this capture before the renderer is torn down. Late callbacks are
    /// ignored and a repeated finish returns nil.
    public func finish() -> Report? {
        guard let capture = intervals.finish() else { return nil }
        sampleResources(final: true)
        let summary = """
        Presented drawable dimensions: \(capture.dimensionsDescription); \(capture.invalidDimensions) invalid dimension samples.
        Presentation capture: \(capture.intervals.count) intervals; \(capture.submitted) submitted; \(capture.missing) callbacks missing at finish; \(capture.invalid) invalid timestamps; \(capture.invalidPairs) invalid pairs; \(capture.segmentBreaks) pause boundaries; \(capture.excluded) submissions beyond limit.
        Presented render paths: \(capture.temporalPresented) temporal reference (\(capture.temporalPairedPresented) with a completed predecessor); \(capture.currentOnlyPresented) current-only.
        \(resources.description)
        """
        let isCompleteAtFixedSize: Bool
        if case .fixed = capture.dimensions { isCompleteAtFixedSize = true }
        else { isCompleteAtFixedSize = false }
        return Report(summary: summary, isCompleteAtFixedSize: isCompleteAtFixedSize, intervals: capture.intervals)
    }

    private func sampleResources(final: Bool = false) {
        let device = self.device
        resources.record(at: CACurrentMediaTime(), final: final) { .init(device: device) }
    }
}
