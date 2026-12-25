/// Versioned mapping from progressive local samples to a reusable prefab
/// placement set. The game owns terrain queries, exclusions, assets and copy IDs.
/// A new detail prefix retains the exact sample index and identity of each
/// surviving candidate; it never refills excluded samples with later points.
public struct ScatterSceneRecipeV1: Sendable {
    public static let recipeVersion = 1
    public static let maximumCandidates = 256
    public static let maximumLocalAxisMeters: Double = 1_000_000

    public enum Failure: Error, Equatable {
        case invalidRecipe, invalidSurface, budget
    }

    public let origin: WorldPosition
    public let extentMeters: SIMD2<Double>
    public let firstCopy: UInt32
    public let seed: UInt64
    public let sourceRevision: UInt64
    public let orientation: SceneRenderOrientation
    public let uniformScale: Float
    public let maximumHeightOffsetMeters: Double

    public init(origin: WorldPosition, extentMeters: SIMD2<Double>, firstCopy: UInt32,
                seed: UInt64, sourceRevision: UInt64, orientation: SceneRenderOrientation = .identity,
                uniformScale: Float = 1, maximumHeightOffsetMeters: Double) throws {
        guard firstCopy != 0, sourceRevision != 0,
              extentMeters.x > 0, extentMeters.y > 0,
              extentMeters.x <= Self.maximumLocalAxisMeters,
              extentMeters.y <= Self.maximumLocalAxisMeters,
              uniformScale.isFinite, uniformScale >= SceneRenderPose.minimumAbsoluteScale,
              uniformScale <= SceneRenderPose.maximumAbsoluteScale,
              (0...Self.maximumLocalAxisMeters).contains(maximumHeightOffsetMeters) else {
            throw Failure.invalidRecipe
        }
        self.origin = origin
        self.extentMeters = extentMeters
        self.firstCopy = firstCopy
        self.seed = seed
        self.sourceRevision = sourceRevision
        self.orientation = orientation
        self.uniformScale = uniformScale
        self.maximumHeightOffsetMeters = maximumHeightOffsetMeters
    }

    /// Resolve one bounded patch to the existing incremental, hashed prefab
    /// generator. Local XZ coordinates are measured from origin, in metres.
    /// The deterministic terrain query returns a relative Y height or nil for
    /// an intentionally excluded point; invalid values reject the entire build.
    /// A consumer must reserve nonoverlapping copy ID ranges for its patches.
    public func build(prefab: ScenePrefabV1, candidateCount: Int, maximumInstances: Int,
                      previous: SeededSceneV1? = nil,
                      cancelled: () -> Bool = { false },
                      surfaceHeight: (SIMD2<Double>) throws -> Double?) throws -> SeededSceneV1 {
        guard (0...Self.maximumCandidates).contains(candidateCount),
              (0...SceneDocument.maximumInstanceCount).contains(maximumInstances),
              candidateCount == 0 || !firstCopy.addingReportingOverflow(UInt32(candidateCount - 1)).overflow
        else { throw Failure.budget }

        if cancelled() { throw CancellationError() }
        let scatter = ProgressiveScatter2D(seed: seed)
        let maximumPlacements = maximumInstances / prefab.count
        var placements: [SeededSceneV1.Placement] = []
        placements.reserveCapacity(min(candidateCount, maximumPlacements))
        for index in 0..<candidateCount {
            if cancelled() { throw CancellationError() }
            let offset = SIMD2<Double>(scatter.point(at: UInt32(index))) * extentMeters
            guard let height = try surfaceHeight(offset) else { continue }
            guard height.isFinite, abs(height) <= maximumHeightOffsetMeters,
                  let position = origin.offset(by: [offset.x, height, offset.y]),
                  let pose = SceneRenderPose(position: position, orientation: orientation,
                                             scale: SIMD3(repeating: uniformScale)) else {
                throw Failure.invalidSurface
            }
            guard placements.count < maximumPlacements else { throw Failure.budget }
            // The resolver already chose the position. No second jitter may
            // move the prefab off its accepted terrain sample.
            placements.append(.init(copy: firstCopy + UInt32(index), root: pose, jitterCentimeters: 0))
        }
        if cancelled() { throw CancellationError() }
        return try SeededSceneV1(prefab: prefab, sourceRevision: sourceRevision, seed: seed,
                                 placements: placements, maximumInstances: maximumInstances,
                                 previous: previous, cancelled: cancelled)
    }
}
