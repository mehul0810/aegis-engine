import AegisCore
import AegisMetal
import Metal
import Dispatch

/// Game-owned controls for one generic snapshot host. Changes made inside the
/// snapshot provider apply to that frame. The AppKit overlay stays at display scale.
@MainActor
public final class NativeAdaptiveScene {
    public var spatialEnabled = true
    public var allowIncrease = true
    private var pressureGate: (decision: ResourcePressurePolicy.Decision?, maximumAge: UInt64)?
    private var pressureHighWater: UInt64?

    /// Enable freshness-checked pressure gating. A missing decision blocks increases.
    /// Missing, out-of-order and future-dated decisions close the gate.
    /// This veto does not grant bytes. The shared ledger still admits allocations.
    public func setPressureDecision(_ decision: ResourcePressurePolicy.Decision?, maximumAgeNanoseconds: UInt64) {
        setPressureDecision(decision, maximumAgeNanoseconds: maximumAgeNanoseconds,
                            receivedAt: DispatchTime.now().uptimeNanoseconds)
    }

    func setPressureDecision(_ decision: ResourcePressurePolicy.Decision?, maximumAgeNanoseconds: UInt64,
                             receivedAt: UInt64) {
        guard let decision, decision.sampledAtMonotonicNanoseconds <= receivedAt,
              pressureHighWater.map({ decision.sampledAtMonotonicNanoseconds > $0 }) ?? true else {
            pressureGate = (nil, maximumAgeNanoseconds)
            return
        }
        pressureHighWater = decision.sampledAtMonotonicNanoseconds
        pressureGate = (decision, maximumAgeNanoseconds)
    }

    public func clearPressureGate() { pressureGate = nil; pressureHighWater = nil }

    func permitsIncrease(at now: UInt64) -> Bool {
        guard allowIncrease else { return false }
        guard let pressureGate else { return true }
        guard let decision = pressureGate.decision,
              decision.isFresh(at: now, maximumAgeNanoseconds: pressureGate.maximumAge),
              decision.status == .withinBudget, decision.priority == .normal else { return false }
        return true
    }
    public private(set) var lastSubmission: AdaptiveSceneResolution.Decision?
    public let maximumFramesInFlight: Int
    public let rendererBudget: SceneSnapshotRendererBudget
    public let sharedBudget: ResourceResidencyBudget
    private let policy: AdaptiveResolution
    private var cut = true
    private(set) var display: NativeReconstructedDisplay?

    /// Request an exact, borderless 4K screen. Command-W closes this host.
    public convenience init?(rendererBudget: SceneSnapshotRendererBudget, sharedBudget: ResourceResidencyBudget,
                             display: NativeReconstructedDisplay, initial: AdaptiveResolution.Tier = .quality,
                             maximumFramesInFlight: Int = 2) {
        self.init(rendererBudget: rendererBudget, sharedBudget: sharedBudget, budgetMilliseconds: 1000 / 60,
                  maximumFramesInFlight: maximumFramesInFlight, profile: .reconstructed4K(initial: initial))
        self.display = display
    }

    private(set) var capture: NativeFrameDiagnosticCaptureSession?

    /// Attach one v2 timing diagnostic to this view before the measured route.
    /// Supply the route origin in CACurrentMediaTime seconds and actual build
    /// and host metadata. Declare the expected first measured tier, which may
    /// differ from the startup tier after warmup.
    /// Visual sampling is opt-in. Hardware declarations still require independent verification.
    public func beginReconstructedCapture(metadata: NativeFrameDiagnosticCaptureSession.Metadata,
                                          routeStartHostTime: Double,
                                          maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests)
        throws -> NativeFrameDiagnosticCaptureSession {
        try beginReconstructedCapture(metadata: metadata, routeStartHostTime: routeStartHostTime,
                                      maximumRequests: maximumRequests, captureVisualSamples: false)
    }

    public func beginReconstructedCapture(metadata: NativeFrameDiagnosticCaptureSession.Metadata,
                                          routeStartHostTime: Double,
                                          maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests,
                                          captureVisualSamples: Bool) throws -> NativeFrameDiagnosticCaptureSession {
        try beginReconstructedCapture(metadata: metadata, routeStartHostTime: routeStartHostTime,
                                      maximumRequests: maximumRequests, captureVisualSamples: captureVisualSamples,
                                      captureResources: false)
    }

    /// Optionally measure process footprint, Metal allocations and thermal state
    /// once per measured route second. Missing coverage withholds the resource CSV.
    public func beginReconstructedCapture(metadata: NativeFrameDiagnosticCaptureSession.Metadata,
                                          routeStartHostTime: Double,
                                          maximumRequests: Int = NativeFrameDiagnosticCaptureSession.maximumPresentationRequests,
                                          captureVisualSamples: Bool, captureResources: Bool)
        throws -> NativeFrameDiagnosticCaptureSession {
        guard capture == nil, case .reconstructed4K = policy.profile,
              metadata.evidenceScope == .physical, metadata.hostProfile == .m1Max32GB,
              NativeFrameDiagnosticCollector.InternalTier.adaptiveM1MaxTiers.contains(where: {
                  $0.width == metadata.target.internalWidth && $0.height == metadata.target.internalHeight
              })
        else { throw NativeFrameDiagnosticCaptureSession.InitializationError.invalidMetadataOrLimits }
        let session = try NativeFrameDiagnosticCaptureSession(metadata: metadata, routeStartHostTime: routeStartHostTime,
                                                               maximumRequests: maximumRequests, adaptive: true,
                                                               captureVisualSamples: captureVisualSamples,
                                                               captureResources: captureResources)
        capture = session
        return session
    }

    public convenience init?(rendererBudget: SceneSnapshotRendererBudget, sharedBudget: ResourceResidencyBudget,
                 budgetMilliseconds: Double, maximumFramesInFlight: Int = 2,
                 minimumScale: AdaptiveResolution.MinimumScale = .threeQuarters) {
        self.init(rendererBudget: rendererBudget, sharedBudget: sharedBudget,
                  budgetMilliseconds: budgetMilliseconds, maximumFramesInFlight: maximumFramesInFlight,
                  profile: .automatic(minimumScale: minimumScale))
    }

    public init?(rendererBudget: SceneSnapshotRendererBudget, sharedBudget: ResourceResidencyBudget,
                 budgetMilliseconds: Double, maximumFramesInFlight: Int = 2,
                 profile: AdaptiveResolution.Profile) {
        guard (1...NativeFrameSubmissions.capacity).contains(maximumFramesInFlight),
              let policy = AdaptiveResolution(budgetMilliseconds: budgetMilliseconds, profile: profile)
        else { return nil }
        self.rendererBudget = rendererBudget
        self.sharedBudget = sharedBudget
        self.maximumFramesInFlight = maximumFramesInFlight
        self.policy = policy
    }

    /// Close admission and drain asynchronously for at most five seconds.
    /// Nil means absent or timed out. On timeout, finish the retained session
    /// to inspect missing callbacks. The recorder never supplies their times.
    public func finishReconstructedCapture() async -> NativeFrameDiagnosticCaptureSession.FinalizationResult? {
        guard let capture else { return nil }
        let seconds = NativeFrameDiagnosticCollector.AdaptiveCapturePolicy.maximumVisualSampleDrainSeconds
        return await capture.finishAfterCallbacks(by: .now() + seconds)
    }

    /// Discard feedback on the next accepted submission. A skipped frame keeps the request.
    public func resetFeedback() { cut = true }

    func beginSession() {
        lastSubmission = nil
        cut = true
    }

    package func submitted(_ decision: AdaptiveSceneResolution.Decision) {
        lastSubmission = decision
        cut = false
    }

    package func makeResolution(renderer: SceneSnapshotRenderer) throws -> AdaptiveSceneResolution {
        try AdaptiveSceneResolution(renderer: renderer, ledger: sharedBudget,
            budgetMilliseconds: policy.budgetMilliseconds, maximumFramesInFlight: maximumFramesInFlight,
            profile: policy.profile)
    }

    package func encode(_ resolution: AdaptiveSceneResolution, snapshot: RenderSceneSnapshot,
                view: SceneRenderIdentifier, output: any MTLTexture, frame: SceneSnapshotFrame)
        throws -> AdaptiveSceneResolution.Decision {
        try resolution.encode(snapshot: snapshot, viewIdentifier: view, output: output, frame: frame,
                              spatialEnabled: spatialEnabled,
                              allowIncrease: permitsIncrease(at: DispatchTime.now().uptimeNanoseconds), reset: cut)
    }
}
