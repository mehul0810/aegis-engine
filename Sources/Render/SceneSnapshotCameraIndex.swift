import AegisCore

/// Reusable CPU broad phase for the same active instance set viewed by moving cameras.
/// An index keeps a copy-on-write reference to the source instance array, never GPU resources.
/// Build outside the frame loop. Drop it when the active set or local origin changes.
public final class SceneSnapshotCameraIndex {
    public static var maximumInstances: Int { SceneSnapshotVisibilityIndex.maximumItemCount }
    /// Logical element bytes including the retained source, excluding spare capacity and build scratch.
    public let logicalByteCount: Int
    private let renderer: SceneSnapshotRendererIdentity
    private let instances: [SceneRenderInstance]
    private let alpha: Float
    private let origin: WorldPosition
    private let axisLimit: Double
    private let hierarchy: SceneSnapshotVisibilityIndex

    init?(snapshot: RenderSceneSnapshot, view: SceneRenderView, renderer: SceneSnapshotRendererIdentity,
          blendSources: Set<SceneRenderIdentifier> = [],
          meshBoundingRadii: [SceneRenderIdentifier: Double],
          lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration]) {
        guard snapshot.instances.count <= Self.maximumInstances else { return nil }
        var items: [SceneSnapshotVisibilityItem] = []
        items.reserveCapacity(snapshot.instances.count)
        for (index, instance) in snapshot.instances.enumerated() {
            guard instance.vertexBlend == 0 || blendSources.contains(instance.meshIdentifier),
                  let pose = instance.pose(at: snapshot.interpolationAlpha),
                  let local = pose.localPosition(relativeTo: view.worldOrigin,
                                                 maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                  let radius = lodGroups[instance.meshIdentifier]?.conservativeRadiusMeters
                    ?? meshBoundingRadii[instance.meshIdentifier], radius.isFinite, radius >= 0,
                  let scale = SceneSnapshotSubmissionPlan.validatedScale(pose, local: local) else { return nil }
            items.append(.init(sourceIndex: index, center: local, radiusMeters: radius * Double(scale)))
        }
        guard let hierarchy = SceneSnapshotVisibilityIndex(items: items) else { return nil }
        self.hierarchy = hierarchy
        self.renderer = renderer
        instances = snapshot.instances
        alpha = snapshot.interpolationAlpha
        origin = view.worldOrigin
        axisLimit = view.maximumAxisOffsetMeters
        logicalByteCount = hierarchy.estimatedStorageBytes + instances.count * MemoryLayout<SceneRenderInstance>.stride
    }

    /// Frame IDs alone cannot catch reused game IDs, motion, rebases or a changed mesh table.
    func matches(_ snapshot: RenderSceneSnapshot, view: SceneRenderView,
                 renderer: SceneSnapshotRendererIdentity) -> Bool {
        self.renderer === renderer && view.worldOrigin == origin && view.maximumAxisOffsetMeters == axisLimit
            && snapshot.interpolationAlpha == alpha && snapshot.instances == instances
    }

    func query(_ frustum: SceneSnapshotCameraFrustum) -> SceneSnapshotVisibilityQuery {
        hierarchy.query(frustum)
    }
}
