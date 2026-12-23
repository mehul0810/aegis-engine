import AegisCore
import AegisMetal
import Metal

/// Game-owned controls for one generic snapshot host. Changes made inside the
/// snapshot provider apply to that frame. The AppKit overlay stays at display scale.
@MainActor
public final class NativeAdaptiveScene {
    public var spatialEnabled = true
    public var allowIncrease = true
    public private(set) var lastSubmission: AdaptiveSceneResolution.Decision?
    public let maximumFramesInFlight: Int
    public let rendererBudget: SceneSnapshotRendererBudget
    public let sharedBudget: ResourceResidencyBudget
    private let policy: AdaptiveResolution
    private var cut = true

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

    /// Discard feedback on the next accepted submission. A skipped frame keeps the request.
    public func resetFeedback() { cut = true }

    func beginSession() {
        lastSubmission = nil
        cut = true
    }

    func submitted(_ decision: AdaptiveSceneResolution.Decision) {
        lastSubmission = decision
        cut = false
    }

    func makeResolution(renderer: SceneSnapshotRenderer) throws -> AdaptiveSceneResolution {
        try AdaptiveSceneResolution(renderer: renderer, ledger: sharedBudget,
            budgetMilliseconds: policy.budgetMilliseconds, maximumFramesInFlight: maximumFramesInFlight,
            profile: policy.profile)
    }

    func encode(_ resolution: AdaptiveSceneResolution, snapshot: RenderSceneSnapshot,
                view: SceneRenderIdentifier, output: any MTLTexture, frame: SceneSnapshotFrame)
        throws -> AdaptiveSceneResolution.Decision {
        try resolution.encode(snapshot: snapshot, viewIdentifier: view, output: output, frame: frame,
                              spatialEnabled: spatialEnabled, allowIncrease: allowIncrease, reset: cut)
    }
}
