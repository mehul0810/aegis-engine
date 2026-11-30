import AegisCore
import simd

/// Explicit opt-in for a per-renderer walking camera. Proxy offsets are relative to the player anchor.
public struct StreetCameraContinuityOptions: Sendable {
    public let proxy: CameraVisibilityProxy
    public let anticipation: Float
    public let speed: Float
    public let diagnosticsEnabled: Bool

    public init(proxy: CameraVisibilityProxy, anticipation: Float, speed: Float,
                diagnosticsEnabled: Bool = false) {
        self.proxy = proxy
        self.anticipation = anticipation
        self.speed = speed
        self.diagnosticsEnabled = diagnosticsEnabled
    }
}

/// Sampled visibility does not guarantee the entire player silhouette is visible.
public enum StreetCameraStatus: Equatable, Sendable {
    case legacy, driving, tracking
    case blocked(proxySamplesVisible: Bool)
    case noInitialView, invalidInput, elapsedRequired
}

/// A value-owned session; copies permit committing state only after successful encoding.
struct StreetCameraSession {
    private let roads: [Bounds]
    private let walls: [Bounds]
    private let occluders: CameraOccluders
    private var solver: CameraContinuity?
    private(set) var lastDiagnostic: CameraContinuity.Diagnostic?
    private var seeded = false
    private var lastDriving: Bool?

    init?(layout: StreetLayout, occluders: CameraOccluders, options: StreetCameraContinuityOptions?) {
        roads = layout.buildings
        walls = layout.pedestrianObstacles
        self.occluders = occluders
        if let options {
            guard let solver = CameraContinuity(proxy: options.proxy, walls: walls, occluders: occluders,
                                                anticipation: options.anticipation, speed: options.speed,
                                                diagnosticsEnabled: options.diagnosticsEnabled) else { return nil }
            self.solver = solver
        }
    }

    mutating func reset() {
        solver?.reset()
        lastDiagnostic = nil
        seeded = false
        lastDriving = nil
    }

    mutating func resolve(scene: SceneSnapshot, aspect: Float, elapsed: Float?) -> (eye: SIMD3<Float>?, target: SIMD3<Float>, status: StreetCameraStatus) {
        lastDiagnostic = nil
        let pose = scene.controlledPose
        let forward = pose.forward
        let distance: Float = scene.driving ? 7 : 4.7
        let unobstructed = pose.position - forward * distance
        let arm = FollowCamera.clearDistance(from: pose.position, toward: unobstructed,
                                             blockers: scene.driving ? roads : walls)
        let position = pose.position - forward * arm
        let original = SIMD3(position.x, scene.driving ? 3.7 : 2.75, position.y)
        let target = SIMD3(pose.position.x + forward.x * 6, scene.driving ? 1.45 : 1.53,
                           pose.position.y + forward.y * 6)
        let preferred = StreetRenderer.occlusionAdjustedEye(anchor: pose.position, target: target, eye: original,
                                                             blockers: walls, occluders: occluders, driving: scene.driving)
        guard solver != nil else { return (preferred, target, .legacy) }
        if lastDriving != scene.driving {
            solver?.reset()
            seeded = false
            lastDriving = scene.driving
        }
        guard !scene.driving else { return (preferred, target, .driving) }
        guard let elapsed else { return (nil, target, .elapsedRequired) }
        guard elapsed.isFinite, elapsed >= 0 else { return (nil, target, .invalidInput) }
        let anchor = SIMD3(pose.position.x, 0, pose.position.y)
        let result: CameraContinuity.Outcome
        var resolvedTarget = target
        if !seeded {
            result = solver!.seed(eye: preferred, anchor: anchor, target: target, aspect: aspect)
            // A failed visibility seed stays rejected until reset or a mode change.
            if case .noInitialView = result { seeded = true }
            if case .tracking = result { seeded = true }
        } else {
            // The solver searches around the unshortened arm. Feeding it the legacy 3D-clipped
            // eye reintroduces the very discontinuity this session is intended to avoid.
            let framed = solver!.updateFramed(anchor: anchor, target: target, preferredEye: original,
                                              aspect: aspect, elapsed: elapsed)
            result = framed.placement
            resolvedTarget = framed.target ?? target
        }
        lastDiagnostic = solver?.lastDiagnostic
        switch result {
        case let .tracking(eye): return (eye, resolvedTarget, .tracking)
        case let .blocked(eye, visible): return (eye, resolvedTarget, .blocked(proxySamplesVisible: visible))
        case .noInitialView: return (nil, target, .noInitialView)
        case .invalidInput: return (nil, target, .invalidInput)
        }
    }
}
