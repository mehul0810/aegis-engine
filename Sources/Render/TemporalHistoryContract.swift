import AegisCore
import simd

/// A renderer-neutral identity for one surface sample across rendered frames.
/// Increment `generation` when an instance is reused or its mesh, LOD, or primitive
/// mapping changes. It denotes the full surface topology, not only entity lifetime.
public struct TemporalSurfaceIdentifier: Equatable, Hashable, Sendable {
    public let instance: SceneRenderIdentifier
    public let generation: UInt64
    public let primitive: UInt64

    public init(instance: SceneRenderIdentifier, generation: UInt64, primitive: UInt64) {
        self.instance = instance
        self.generation = generation
        self.primitive = primitive
    }
}

/// The view state that must match before a completed frame can supply history.
/// Camera motion and per-instance motion remain valid inputs; only explicit cuts reset them.
public struct TemporalHistoryFrameKey: Equatable, Sendable {
    public static let maximumTargetDimension = 16_384

    public let view: SceneRenderIdentifier
    public let width: Int
    public let height: Int
    public let worldOrigin: WorldPosition
    public let cameraCutEpoch: UInt64

    public init?(view: SceneRenderIdentifier, width: Int, height: Int,
                 worldOrigin: WorldPosition, cameraCutEpoch: UInt64) {
        guard (1...Self.maximumTargetDimension).contains(width),
              (1...Self.maximumTargetDimension).contains(height) else { return nil }
        self.view = view
        self.width = width
        self.height = height
        self.worldOrigin = worldOrigin
        self.cameraCutEpoch = cameraCutEpoch
    }
}

public enum TemporalHistoryResetReason: Equatable, Sendable {
    case initial
    case viewChanged
    case resize
    case worldOriginChanged
    case cameraCut
    case skippedFrame
    case streamedSceneChanged
    case submissionFailed
    case invalidInput
}

public enum TemporalHistoryFrameDecision: Equatable, Sendable {
    case framesCompatible
    case currentFrameOnly(TemporalHistoryResetReason)
}

public enum TemporalHistorySampleRejection: Equatable, Sendable {
    case unsupportedCurrentSurface
    case newlyRevealed
    case surfaceChanged
    case outsideViewport
    case invalidDepth
    case depthMismatch
    case subpixelMismatch
    case invalidInput
}

public enum TemporalHistorySampleDecision: Equatable, Sendable {
    /// Sampled identity, pixel-center and depth checks passed; this is not proof of visibility.
    case eligibleBySampledGeometry
    case currentFrameOnly(TemporalHistorySampleRejection)
}

/// Shared validity rules for temporal diagnostics and future render paths.
/// This value owns no render targets and makes no claims about color accumulation.
public enum TemporalHistoryContract {
    public static let defaultDepthTolerance: Float = 0.00001
    public static let defaultPixelCenterTolerance: Float = 0.125

    /// Call with the most recently completed frame key. Pass `nil` after a skipped,
    /// failed, or otherwise untracked frame; explicit invalidation takes precedence.
    public static func frameDecision(previous: TemporalHistoryFrameKey?, current: TemporalHistoryFrameKey,
                                     invalidation: TemporalHistoryResetReason? = nil) -> TemporalHistoryFrameDecision {
        if let invalidation { return .currentFrameOnly(invalidation) }
        guard let previous else { return .currentFrameOnly(.initial) }
        if previous.view != current.view { return .currentFrameOnly(.viewChanged) }
        if previous.width != current.width || previous.height != current.height {
            return .currentFrameOnly(.resize)
        }
        if previous.worldOrigin != current.worldOrigin { return .currentFrameOnly(.worldOriginChanged) }
        if previous.cameraCutEpoch != current.cameraCutEpoch { return .currentFrameOnly(.cameraCut) }
        return .framesCompatible
    }

    /// Tests one reprojected sample after the frame-level decision allowed a frame pair.
    /// A passing result is sampled geometric eligibility only; it does not prove that
    /// no unsampled occluder covered the reprojected point or authorize color reuse.
    /// Surface IDs must be stable for the same full mesh/LOD/primitive generation.
    /// Depth uses normalized Metal 0...1 values; pixels use top-left coordinates.
    public static func sampleDecision(currentSurface: TemporalSurfaceIdentifier?,
                                      previousSurface: TemporalSurfaceIdentifier?,
                                      reprojectedPreviousPixel: SIMD2<Float>,
                                      sampledPreviousPixelCenter: SIMD2<Float>,
                                      projectedPreviousDepth: Float,
                                      sampledPreviousDepth: Float,
                                      width: Int, height: Int)
        -> TemporalHistorySampleDecision {
        guard (1...TemporalHistoryFrameKey.maximumTargetDimension).contains(width),
              (1...TemporalHistoryFrameKey.maximumTargetDimension).contains(height) else {
            return .currentFrameOnly(.invalidInput)
        }
        guard let currentSurface else { return .currentFrameOnly(.unsupportedCurrentSurface) }
        guard let previousSurface else { return .currentFrameOnly(.newlyRevealed) }
        guard currentSurface == previousSurface else { return .currentFrameOnly(.surfaceChanged) }

        let x = reprojectedPreviousPixel.x, y = reprojectedPreviousPixel.y
        let sx = sampledPreviousPixelCenter.x, sy = sampledPreviousPixelCenter.y
        guard x.isFinite, y.isFinite, sx.isFinite, sy.isFinite,
              x >= 0, x < Float(width), y >= 0, y < Float(height),
              sx >= 0.5, sx <= Float(width) - 0.5,
              sy >= 0.5, sy <= Float(height) - 0.5 else {
            return .currentFrameOnly(.outsideViewport)
        }
        guard Self.isPixelCenter(sx), Self.isPixelCenter(sy),
              abs(x - sx) <= defaultPixelCenterTolerance,
              abs(y - sy) <= defaultPixelCenterTolerance else {
            return .currentFrameOnly(.subpixelMismatch)
        }
        guard projectedPreviousDepth.isFinite, sampledPreviousDepth.isFinite,
              (0...1).contains(projectedPreviousDepth), (0...1).contains(sampledPreviousDepth) else {
            return .currentFrameOnly(.invalidDepth)
        }
        guard abs(projectedPreviousDepth - sampledPreviousDepth) <= defaultDepthTolerance else {
            return .currentFrameOnly(.depthMismatch)
        }
        return .eligibleBySampledGeometry
    }

    private static func isPixelCenter(_ value: Float) -> Bool {
        abs((value - 0.5) - (value - 0.5).rounded()) <= 0.0001
    }
}

/// One generic scene sample projected from a completed mesh or deformation slot.
/// Coordinates are input pixels, positive down. Depth follows Metal's [0, 1] range.
/// Keep previous samples only for successfully completed frames.
public struct SceneTemporalSample: Sendable {
    public let frame: TemporalHistoryFrameKey
    public let surface: TemporalSurfaceIdentifier
    public let mesh: SceneRenderIdentifier
    public let pixel: SIMD2<Float>
    public let depth: Float
    public let jitter: SIMD2<Float>

    /// Use the rendered interpolation alpha and the actual raster shift. Supply
    /// the same object-space point across rigid frames, or the corresponding
    /// deformed point from each skinned frame. Change generation on LOD swaps.
    public init?(frame: TemporalHistoryFrameKey, surface: TemporalSurfaceIdentifier,
                 view: SceneRenderView, instance: SceneRenderInstance, alpha: Float,
                 objectPoint: SIMD3<Float>, jitter: SIMD2<Float>) {
        guard instance.vertexBlend == 0, frame.view == view.identifier, frame.worldOrigin == view.worldOrigin,
              surface.instance == instance.identifier, instance.isVisible(in: view),
              abs(jitter.x) <= 0.5, abs(jitter.y) <= 0.5,
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: alpha),
              let pose = instance.pose(at: alpha),
              let local = instance.localPosition(in: view, at: alpha),
              SceneSnapshotSubmissionPlan.validatedScale(pose, local: local) != nil else { return nil }
        let rotated = SceneSnapshotCameraMath.rotate(objectPoint * pose.scale, by: pose.orientation.xyzw)
        let clip = camera.viewProjection * SIMD4<Float>(local + rotated, 1)
        guard clip.w.isFinite, clip.w > 0, clip.z >= 0, clip.z <= clip.w else { return nil }
        let x = (clip.x / clip.w + 1) * 0.5 * Float(frame.width) + jitter.x
        let y = (1 - clip.y / clip.w) * 0.5 * Float(frame.height) + jitter.y
        guard x >= 0, x < Float(frame.width), y >= 0, y < Float(frame.height) else { return nil }
        self.frame = frame
        self.surface = surface
        self.mesh = instance.meshIdentifier
        self.pixel = [x, y]
        self.depth = clip.z / clip.w
        self.jitter = jitter
    }

    /// Motion excludes jitter. For raster reprojection add previous jitter
    /// minus current jitter. Validate sampled visibility with sampleDecision
    /// before reusing color. Pass an invalidation for skipped or failed frames.
    public func motion(from previous: Self?, invalidation: TemporalHistoryResetReason? = nil) -> SIMD2<Float>? {
        guard let previous, previous.surface == surface, previous.mesh == mesh,
              TemporalHistoryContract.frameDecision(previous: previous.frame, current: frame,
                  invalidation: invalidation) == .framesCompatible else { return nil }
        return (previous.pixel - previous.jitter) - (pixel - jitter)
    }
}
