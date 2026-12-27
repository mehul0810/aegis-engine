import simd

/// A nonzero identifier whose meaning and lifetime are owned by the consuming game.
/// IDs in the view, instance, entity, and mesh namespaces are compared only within their namespace.
public struct SceneRenderIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: UInt64

    public init?(rawValue: UInt64) {
        guard rawValue != 0 else { return nil }
        self.rawValue = rawValue
    }
}

private enum SceneWorldPositionInterpolation {
    static func between(_ start: WorldPosition, _ end: WorldPosition, alpha: Float) -> WorldPosition? {
        let amount = Double(alpha)
        let a = start.meters
        let b = end.meters
        let value = SIMD3<Double>(
            scalar(a.x, b.x, amount),
            scalar(a.y, b.y, amount),
            scalar(a.z, b.z, amount)
        )
        return WorldPosition(meters: value)
    }

    private static func scalar(_ start: Double, _ end: Double, _ alpha: Double) -> Double {
        if alpha == 0 { return start }
        if alpha == 1 { return end }
        if (start < 0 && end > 0) || (start > 0 && end < 0) {
            return start * (1 - alpha) + end * alpha
        }
        let difference = end - start
        return alpha <= 0.5
            ? start + difference * alpha
            : end - difference * (1 - alpha)
    }
}

/// A normalized quaternion stored as x, y, z, w.
public struct SceneRenderOrientation: Equatable, Sendable {
    public let xyzw: SIMD4<Float>

    public static let identity = SceneRenderOrientation(xyzw: [0, 0, 0, 1])!

    public init?(xyzw: SIMD4<Float>) {
        guard Self.isFinite(xyzw) else { return nil }
        let largest = max(max(abs(xyzw.x), abs(xyzw.y)), max(abs(xyzw.z), abs(xyzw.w)))
        guard largest > 0 else { return nil }
        let scaled = xyzw / largest
        let length = sqrt(simd_dot(scaled, scaled))
        guard length.isFinite, length > 0 else { return nil }
        self.xyzw = scaled / length
    }

    public func interpolated(to other: Self, alpha: Float) -> Self? {
        guard alpha.isFinite, (0...1).contains(alpha) else { return nil }
        if alpha == 0 { return self }
        if alpha == 1 { return other }
        var end = other.xyzw
        var cosine = simd_dot(xyzw, end)
        if cosine < 0 {
            end = -end
            cosine = -cosine
        }
        cosine = min(1, max(-1, cosine))
        let result: SIMD4<Float>
        if cosine > 0.9995 {
            result = xyzw + (end - xyzw) * alpha
        } else {
            let angle = acos(cosine)
            let sine = sin(angle)
            guard sine.isFinite, sine > 0 else { return nil }
            let startWeight = sin((1 - alpha) * angle) / sine
            let endWeight = sin(alpha * angle) / sine
            result = xyzw * startWeight + end * endWeight
        }
        return Self(xyzw: result)
    }

    private static func isFinite(_ value: SIMD4<Float>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite && value.w.isFinite
    }
}

/// A game-authored world transform for one render instance.
/// Positions remain absolute double-precision metres; local Float conversion is view-budgeted.
public struct SceneRenderPose: Equatable, Sendable {
    public static let minimumAbsoluteScale: Float = 0.000_001
    public static let maximumAbsoluteScale: Float = 1_000_000

    public let position: WorldPosition
    public let orientation: SceneRenderOrientation
    public let scale: SIMD3<Float>

    public init?(position: WorldPosition, orientation: SceneRenderOrientation,
                 scale: SIMD3<Float> = SIMD3(repeating: 1)) {
        guard Self.isValidScale(scale) else { return nil }
        self.position = position
        self.orientation = orientation
        self.scale = scale
    }

    public func interpolated(to other: Self, alpha: Float) -> Self? {
        guard let interpolatedScale = sampledScale(to: other, alpha: alpha) else { return nil }
        guard let position = SceneWorldPositionInterpolation.between(position, other.position, alpha: alpha),
              let orientation = orientation.interpolated(to: other.orientation, alpha: alpha) else { return nil }
        return Self(position: position, orientation: orientation, scale: interpolatedScale)
    }

    func hasValidInterpolatedScale(to other: Self, alpha: Float) -> Bool {
        sampledScale(to: other, alpha: alpha) != nil
    }

    public func localPosition(relativeTo origin: WorldPosition,
                              maximumAxisOffsetMeters: Double) -> SIMD3<Float>? {
        position.relative(to: origin, maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }

    /// Uses the same explicit precision budget as sector admission and local queries.
    public func localPosition(in frame: WorldPosition.LocalFrame) -> SIMD3<Float>? {
        frame.localPosition(of: position)
    }

    private static func isValidScale(_ value: SIMD3<Float>) -> Bool {
        isValidScaleComponent(value.x) && isValidScaleComponent(value.y) && isValidScaleComponent(value.z)
    }

    private static func isValidScaleComponent(_ value: Float) -> Bool {
        value.isFinite && abs(value) >= minimumAbsoluteScale && abs(value) <= maximumAbsoluteScale
    }

    private func sampledScale(to other: Self, alpha: Float) -> SIMD3<Float>? {
        guard alpha.isFinite, (0...1).contains(alpha) else { return nil }
        let value = SIMD3<Float>(
            Self.interpolateScaleComponent(scale.x, other.scale.x, alpha),
            Self.interpolateScaleComponent(scale.y, other.scale.y, alpha),
            Self.interpolateScaleComponent(scale.z, other.scale.z, alpha)
        )
        return Self.isValidScale(value) ? value : nil
    }

    private static func interpolateScaleComponent(_ start: Float, _ end: Float, _ alpha: Float) -> Float {
        if alpha == 0 { return start }
        if alpha == 1 { return end }
        if (start < 0 && end > 0) || (start > 0 && end < 0) {
            return start * (1 - alpha) + end * alpha
        }
        let difference = end - start
        return alpha <= 0.5
            ? start + difference * alpha
            : end - difference * (1 - alpha)
    }
}

/// Camera state shared by render views and sampled using the snapshot interpolation alpha.
public struct SceneCameraPose: Equatable, Sendable {
    public let position: WorldPosition
    public let orientation: SceneRenderOrientation

    public init(position: WorldPosition, orientation: SceneRenderOrientation) {
        self.position = position
        self.orientation = orientation
    }

    public func interpolated(to other: Self, alpha: Float) -> Self? {
        guard alpha.isFinite, (0...1).contains(alpha) else { return nil }
        guard let position = SceneWorldPositionInterpolation.between(position, other.position, alpha: alpha),
              let orientation = orientation.interpolated(to: other.orientation, alpha: alpha) else { return nil }
        return Self(position: position, orientation: orientation)
    }
}

/// Perspective values selected by a game or a particular render view.
public struct ScenePerspectiveProjection: Equatable, Sendable {
    public let verticalFieldOfViewRadians: Float
    public let aspectRatio: Float
    public let nearPlaneMeters: Float
    public let farPlaneMeters: Float

    public init?(verticalFieldOfViewRadians: Float, aspectRatio: Float,
                 nearPlaneMeters: Float, farPlaneMeters: Float) {
        guard verticalFieldOfViewRadians.isFinite, verticalFieldOfViewRadians > 0,
              verticalFieldOfViewRadians < Float.pi,
              aspectRatio.isFinite, aspectRatio > 0,
              nearPlaneMeters.isFinite, nearPlaneMeters > 0,
              farPlaneMeters.isFinite, farPlaneMeters > nearPlaneMeters else { return nil }
        self.verticalFieldOfViewRadians = verticalFieldOfViewRadians
        self.aspectRatio = aspectRatio
        self.nearPlaneMeters = nearPlaneMeters
        self.farPlaneMeters = farPlaneMeters
    }
}

/// One optional, view-wide directional key light for the generic scene renderer.
/// Intensity is a relative linear-radiance multiplier, not a calibrated lux value.
public struct SceneRenderDirectionalLight: Equatable, Sendable {
    public static let maximumIntensity: Float = 64

    /// Unit vector pointing from a shaded surface toward the light source.
    public let directionTowardLight: SIMD3<Float>
    /// Linear RGB light color; each channel is bounded to 0...1.
    public let linearColor: SIMD3<Float>
    /// Relative intensity multiplier bounded to 0...64.
    public let intensity: Float

    public init?(directionTowardLight: SIMD3<Float>, linearColor: SIMD3<Float>, intensity: Float) {
        let largest = max(abs(directionTowardLight.x), max(abs(directionTowardLight.y), abs(directionTowardLight.z)))
        guard largest.isFinite, largest > 0,
              Self.isUnitColor(linearColor), intensity.isFinite,
              (0...Self.maximumIntensity).contains(intensity) else { return nil }
        let scaled = directionTowardLight / largest
        let length = sqrt(simd_dot(scaled, scaled))
        guard length.isFinite, length > 0 else { return nil }
        self.directionTowardLight = scaled / length
        self.linearColor = linearColor
        self.intensity = intensity
    }

    private static func isUnitColor(_ value: SIMD3<Float>) -> Bool {
        value.x.isFinite && (0...1).contains(value.x)
            && value.y.isFinite && (0...1).contains(value.y)
            && value.z.isFinite && (0...1).contains(value.z)
    }
}

/// One camera view. The game chooses a nearby world origin and local-axis conversion budget.
public struct SceneRenderView: Equatable, Sendable {
    public let identifier: SceneRenderIdentifier
    // Reuse the gap before the aligned pose so nil preserves existing byte budgets.
    /// Optional preintegrated planar metal response for the current lighting region.
    public private(set) var specularResponse: SceneSpecularResponse?
    public let previousCameraPose: SceneCameraPose
    public let currentCameraPose: SceneCameraPose
    public let projection: ScenePerspectiveProjection
    public let worldOrigin: WorldPosition
    public let maximumAxisOffsetMeters: Double
    public let visibilityMask: UInt64
    public let directionalLight: SceneRenderDirectionalLight?
    /// Optional view-wide diffuse image-probe response. The game selects one
    /// probe per view and connected lighting region; it has no baked visibility.
    public let diffuseIrradianceProbe: SceneDiffuseIrradianceProbe?

    /// Attaches the caller's current response. Pass nil to restore the sky path.
    public func withSpecularResponse(_ response: SceneSpecularResponse?) -> Self {
        var copy = self
        copy.specularResponse = response
        return copy
    }

    public init?(identifier: SceneRenderIdentifier,
                 previousCameraPose: SceneCameraPose, currentCameraPose: SceneCameraPose,
                 projection: ScenePerspectiveProjection, worldOrigin: WorldPosition,
                 maximumAxisOffsetMeters: Double, visibilityMask: UInt64 = .max,
                 directionalLight: SceneRenderDirectionalLight? = nil,
                 diffuseIrradianceProbe: SceneDiffuseIrradianceProbe? = nil) {
        guard maximumAxisOffsetMeters.isFinite, maximumAxisOffsetMeters > 0,
              maximumAxisOffsetMeters <= Double(Float.greatestFiniteMagnitude),
              previousCameraPose.position.relative(to: worldOrigin,
                  maximumAxisOffsetMeters: maximumAxisOffsetMeters) != nil,
              currentCameraPose.position.relative(to: worldOrigin,
                  maximumAxisOffsetMeters: maximumAxisOffsetMeters) != nil else { return nil }
        self.identifier = identifier
        self.previousCameraPose = previousCameraPose
        self.currentCameraPose = currentCameraPose
        self.projection = projection
        self.worldOrigin = worldOrigin
        self.maximumAxisOffsetMeters = maximumAxisOffsetMeters
        self.visibilityMask = visibilityMask
        self.directionalLight = directionalLight
        self.diffuseIrradianceProbe = diffuseIrradianceProbe
    }

    public func cameraPose(at alpha: Float) -> SceneCameraPose? {
        previousCameraPose.interpolated(to: currentCameraPose, alpha: alpha)
    }

    public func localCameraPosition(at alpha: Float) -> SIMD3<Float>? {
        cameraPose(at: alpha)?.position.relative(to: worldOrigin,
                                                  maximumAxisOffsetMeters: maximumAxisOffsetMeters)
    }
}

/// One game-owned mesh instance captured between two fixed simulation states.
public struct SceneRenderInstance: Equatable, Sendable {
    public let identifier: SceneRenderIdentifier
    public let entityIdentifier: SceneRenderIdentifier
    public let meshIdentifier: SceneRenderIdentifier
    /// Linear vertex blend toward the mesh table's declared target. The
    /// weight is for this snapshot, independent of rigid pose interpolation.
    public private(set) var vertexBlend: Float = 0
    public let previousPose: SceneRenderPose
    public let currentPose: SceneRenderPose
    public let visibilityMask: UInt64

    public init(identifier: SceneRenderIdentifier, entityIdentifier: SceneRenderIdentifier,
                meshIdentifier: SceneRenderIdentifier, previousPose: SceneRenderPose,
                currentPose: SceneRenderPose, visibilityMask: UInt64 = .max) {
        self.identifier = identifier
        self.entityIdentifier = entityIdentifier
        self.meshIdentifier = meshIdentifier
        self.previousPose = previousPose
        self.currentPose = currentPose
        self.visibilityMask = visibilityMask
    }

    public func blendingVertices(by weight: Float) -> Self? {
        guard weight.isFinite, (0...1).contains(weight) else { return nil }
        var copy = self
        copy.vertexBlend = weight
        return copy
    }

    public func pose(at alpha: Float) -> SceneRenderPose? {
        previousPose.interpolated(to: currentPose, alpha: alpha)
    }

    func hasValidInterpolatedPose(at alpha: Float) -> Bool {
        previousPose.hasValidInterpolatedScale(to: currentPose, alpha: alpha)
    }

    public func isVisible(in view: SceneRenderView) -> Bool {
        visibilityMask & view.visibilityMask != 0
    }

    public func localPosition(in view: SceneRenderView, at alpha: Float) -> SIMD3<Float>? {
        pose(at: alpha)?.localPosition(relativeTo: view.worldOrigin,
                                       maximumAxisOffsetMeters: view.maximumAxisOffsetMeters)
    }
}

/// Per-frame limits selected by the game. Hard ceilings bound per-frame validation and payload work.
public struct SceneRenderSnapshotBudget: Equatable, Sendable {
    public static let maximumViewCount = 16
    public static let maximumInstanceCount = 262_144
    public static let maximumLogicalElementBytes = 256 * 1024 * 1024

    public let maximumViews: Int
    public let maximumInstances: Int
    public let maximumLogicalBytes: Int

    public init?(maximumViews: Int, maximumInstances: Int, maximumLogicalBytes: Int) {
        guard (1...Self.maximumViewCount).contains(maximumViews),
              (0...Self.maximumInstanceCount).contains(maximumInstances),
              (1...Self.maximumLogicalElementBytes).contains(maximumLogicalBytes) else { return nil }
        self.maximumViews = maximumViews
        self.maximumInstances = maximumInstances
        self.maximumLogicalBytes = maximumLogicalBytes
    }
}

/// A vertical XY sheet, optionally split by a centered full-height opening.
/// The incident environment is a linear RGB horizon gradient. The caller
/// places any rain in front of the sheet, never behind or straddling it.
public struct SceneGlazing: Equatable, Sendable {
    public let minimum, maximum: WorldPosition
    public let openingFraction, absorption: Float
    public let upper, lower: SIMD3<Float>
    public let visibilityMask: UInt64

    public init?(minimum: WorldPosition, maximum: WorldPosition, openingFraction: Float = 0,
                 absorption: Float, upper: SIMD3<Float>, lower: SIMD3<Float>, visibilityMask: UInt64 = .max) {
        let span = maximum.meters - minimum.meters
        guard span.z == 0, (0.05...64).contains(span.x), (0.05...64).contains(span.y),
              (0...0.95).contains(openingFraction), (0...1).contains(absorption),
              (0..<3).allSatisfy({ (0...16).contains(upper[$0]) && (0...16).contains(lower[$0]) })
        else { return nil }
        self.minimum = minimum
        self.maximum = maximum
        self.openingFraction = openingFraction
        self.absorption = absorption
        self.upper = upper
        self.lower = lower
        self.visibilityMask = visibilityMask
    }
}

/// One opaque XY rectangle facing +Z. The caller supplies the diffuse
/// reflectance of an existing surface for a single indirect lighting bounce.
public struct SceneBouncePanel: Equatable, Sendable {
    public static let maximumCount = 12
    public let center: WorldPosition
    public let halfSizeMeters: SIMD2<Float>
    public let albedo: SIMD3<Float>
    public let visibilityMask: UInt64

    /// Author-supplied visible fraction of the directional source at this panel.
    /// The renderer does not trace from a panel to the sun or to receivers.
    public let directionalExposure: Float

    public init?(center: WorldPosition, halfSizeMeters: SIMD2<Float>, albedo: SIMD3<Float>,
                 visibilityMask: UInt64 = .max) {
        self.init(center: center, halfSizeMeters: halfSizeMeters, albedo: albedo,
                  directionalExposure: 0, visibilityMask: visibilityMask)
    }

    public init?(center: WorldPosition, halfSizeMeters: SIMD2<Float>, albedo: SIMD3<Float>,
                 directionalExposure: Float, visibilityMask: UInt64 = .max) {
        guard (0...1).contains(directionalExposure) else { return nil }
        self.directionalExposure = directionalExposure
        guard (0.02...16).contains(halfSizeMeters.x), (0.02...16).contains(halfSizeMeters.y),
              (0..<3).allSatisfy({ (0...1).contains(albedo[$0]) }) else { return nil }
        self.center = center
        self.halfSizeMeters = halfSizeMeters
        self.albedo = albedo
        self.visibilityMask = visibilityMask
    }
}

/// Opt-in direct sunlight blocker for the snapshot PBR raster path.
/// The author supplies conservative opaque boxes, never inferred from transparent meshes.
public struct SceneSunBlocker: Equatable, Sendable {
    public static let maximumCount = 16
    public let minimum, maximum: WorldPosition
    public let visibilityMask: UInt64
    /// Opt-in hard proxy visibility for direct snapshot point and spot lights.
    /// Boxes containing the receiver, and boxes entered within 1 mm of it,
    /// are ignored to limit self-shadowing. This may leak light near a wall.
    /// The bias uses local Float coordinates; precision degrades at large local offsets.
    /// It does not provide soft shadows, transparent transmission, or indirect visibility.
    public let occludesLocalLights: Bool

    public init?(minimum: WorldPosition, maximum: WorldPosition, visibilityMask: UInt64 = .max) {
        self.init(minimum: minimum, maximum: maximum, visibilityMask: visibilityMask, occludesLocalLights: false)
    }

    public init?(minimum: WorldPosition, maximum: WorldPosition, visibilityMask: UInt64 = .max,
                 occludesLocalLights: Bool) {
        let extent = maximum.meters - minimum.meters
        guard (0..<3).allSatisfy({ (0.01...1024).contains(extent[$0]) }) else { return nil }
        self.minimum = minimum
        self.maximum = maximum
        self.visibilityMask = visibilityMask
        self.occludesLocalLights = occludesLocalLights
    }
}

/// Immutable renderer-neutral input for one frame, shared across multiple game-selected views.
/// Opaque mesh IDs resolve in the consuming game's asset registry; this value owns no assets or GPU resources.
public struct RenderSceneSnapshot: Equatable, Sendable {
    public let frameIdentifier: UInt64
    public let interpolationAlpha: Float
    public let views: [SceneRenderView]
    public let instances: [SceneRenderInstance]
    /// Selected in stable light ID order and transformed into each view's own local frame.
    public let lightsByView: [SceneRenderIdentifier: [SceneViewLocalLight]]
    /// An omitted entry preserves the renderer's original fog. An explicit neutral entry disables it.
    public let atmospheres: [SceneRenderIdentifier: SceneAtmosphere]
    public let rain: SceneRainVolume?
    public let glazing: SceneGlazing?
    /// Additional parallel sheets for raster compositing. The trace path only supports glazing.
    public let rasterPanes: [SceneGlazing]
    public let sunBlockers: [SceneSunBlocker]
    public let bouncePanels: [SceneBouncePanel]
    /// Logical element payload only; array capacity, temporary validation scratch, referenced assets,
    /// and driver/GPU memory are excluded. Snapshot budgets cap instance count before scratch allocation.
    public let logicalElementByteCount: Int

    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget) {
        self.init(frameIdentifier: frameIdentifier, interpolationAlpha: interpolationAlpha,
                  views: views, instances: instances, budget: budget, localLights: nil)
    }

    /// Reject a mismatched atmosphere, unrepresentable emitter or over-budget view
    /// before any renderer sees the frame. Only selected lights are retained.
    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget, localLights: SceneLocalLightSet?,
                 atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                 maximumLightsPerView: Int = SceneLocalLightSet.maximumLightsPerView) {
        self.init(frameIdentifier: frameIdentifier, interpolationAlpha: interpolationAlpha,
                  views: views, instances: instances, budget: budget, localLights: localLights,
                  atmospheres: atmospheres, maximumLightsPerView: maximumLightsPerView, rain: nil)
    }

    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget, localLights: SceneLocalLightSet?,
                 atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                 maximumLightsPerView: Int = SceneLocalLightSet.maximumLightsPerView,
                 rain: SceneRainVolume?) {
        self.init(frameIdentifier: frameIdentifier, interpolationAlpha: interpolationAlpha,
                  views: views, instances: instances, budget: budget, localLights: localLights,
                  atmospheres: atmospheres, maximumLightsPerView: maximumLightsPerView, rain: rain, glazing: nil)
    }

    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget, localLights: SceneLocalLightSet?,
                 atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                 maximumLightsPerView: Int = SceneLocalLightSet.maximumLightsPerView,
                 rain: SceneRainVolume?, glazing: SceneGlazing?) {
        self.init(frameIdentifier: frameIdentifier, interpolationAlpha: interpolationAlpha,
                  views: views, instances: instances, budget: budget, localLights: localLights,
                  atmospheres: atmospheres, maximumLightsPerView: maximumLightsPerView, rain: rain,
                  glazing: glazing, bouncePanels: [])
    }

    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget, localLights: SceneLocalLightSet?,
                 atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                 maximumLightsPerView: Int = SceneLocalLightSet.maximumLightsPerView,
                 rain: SceneRainVolume?, glazing: SceneGlazing?, bouncePanels: [SceneBouncePanel]) {
        self.init(frameIdentifier: frameIdentifier, interpolationAlpha: interpolationAlpha, views: views,
                  instances: instances, budget: budget, localLights: localLights, atmospheres: atmospheres,
                  maximumLightsPerView: maximumLightsPerView, rain: rain, glazing: glazing,
                  bouncePanels: bouncePanels, sunBlockers: [])
    }

    public init?(frameIdentifier: UInt64, interpolationAlpha: Float,
                 views: [SceneRenderView], instances: [SceneRenderInstance],
                 budget: SceneRenderSnapshotBudget, localLights: SceneLocalLightSet?,
                 atmospheres: [SceneRenderIdentifier: SceneAtmosphere] = [:],
                 maximumLightsPerView: Int = SceneLocalLightSet.maximumLightsPerView,
                 rain: SceneRainVolume?, glazing: SceneGlazing?, bouncePanels: [SceneBouncePanel],
                 sunBlockers: [SceneSunBlocker], rasterPanes: [SceneGlazing] = []) {
        guard sunBlockers.count <= SceneSunBlocker.maximumCount else { return nil }
        guard rasterPanes.count <= 7 else { return nil }
        self.rasterPanes = rasterPanes
        self.sunBlockers = sunBlockers
        guard bouncePanels.count <= SceneBouncePanel.maximumCount else { return nil }
        // All accepted reflected rays travel toward -Z. Stable far-to-near
        // order lets a feathered edge reveal the surface behind it.
        self.bouncePanels = bouncePanels.sorted { $0.center.meters.z < $1.center.meters.z }
        guard interpolationAlpha.isFinite, (0...1).contains(interpolationAlpha),
              (1...budget.maximumViews).contains(views.count),
              atmospheres.count <= views.count,
              (0...SceneLocalLightSet.maximumLightsPerView).contains(maximumLightsPerView),
              instances.count <= budget.maximumInstances else { return nil }

        let (viewBytes, viewOverflow) = views.count.multipliedReportingOverflow(
            by: MemoryLayout<SceneRenderView>.stride)
        let (instanceBytes, instanceOverflow) = instances.count.multipliedReportingOverflow(
            by: MemoryLayout<SceneRenderInstance>.stride)
        let (totalBytes, totalOverflow) = viewBytes.addingReportingOverflow(instanceBytes)
        guard !viewOverflow, !instanceOverflow, !totalOverflow,
              totalBytes <= budget.maximumLogicalBytes else { return nil }

        for view in views where view.cameraPose(at: interpolationAlpha) == nil { return nil }
        for instance in instances where !instance.hasValidInterpolatedPose(at: interpolationAlpha) { return nil }

        var viewIdentifiers = Set<SceneRenderIdentifier>()
        viewIdentifiers.reserveCapacity(views.count)
        for view in views where !viewIdentifiers.insert(view.identifier).inserted { return nil }
        guard atmospheres.keys.allSatisfy(viewIdentifiers.contains) else { return nil }
        // At most 16 atmospheres and 16 × 32 selected lights. Count each retained copy.
        let keyBytes = MemoryLayout<SceneRenderIdentifier>.stride
        var payload = totalBytes + atmospheres.count * (keyBytes + MemoryLayout<SceneAtmosphere>.stride)
        payload += views.reduce(0) { total, view in
            total + (view.diffuseIrradianceProbe == nil ? 0 : SceneDiffuseIrradianceProbe.logicalCoefficientBytes)
                + (view.specularResponse == nil ? 0 : SceneSpecularResponse.logicalCoefficientBytes)
        }
        payload += sunBlockers.count * MemoryLayout<SceneSunBlocker>.stride
        payload += bouncePanels.count * MemoryLayout<SceneBouncePanel>.stride
        for panel in bouncePanels {
            let half = SIMD3<Double>(Double(panel.halfSizeMeters.x), Double(panel.halfSizeMeters.y), 0)
            guard let lower = panel.center.offset(by: -half), let upper = panel.center.offset(by: half) else { return nil }
            for view in views where panel.visibilityMask & view.visibilityMask != 0 {
                guard let a = lower.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      let b = upper.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      a.x < b.x, a.y < b.y else { return nil }
            }
        }
        if let rain {
            payload += MemoryLayout<SceneRainVolume>.stride
            for view in views where rain.visibilityMask & view.visibilityMask != 0 {
                guard let low = rain.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      let high = rain.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      (0..<3).allSatisfy({ (0.5...128).contains(high[$0] - low[$0]) }) else { return nil }
            }
        }
        self.rain = rain
        self.glazing = glazing
        for glazing in rasterPanes + [glazing].compactMap({ $0 }) {
            payload += MemoryLayout<SceneGlazing>.stride
            for view in views where glazing.visibilityMask & view.visibilityMask != 0 {
                guard let lo = glazing.minimum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      let hi = glazing.maximum.relative(to: view.worldOrigin, maximumAxisOffsetMeters: view.maximumAxisOffsetMeters),
                      hi.x > lo.x, hi.y > lo.y else { return nil }
            }
        }
        guard payload <= budget.maximumLogicalBytes else { return nil }
        var selections: [SceneRenderIdentifier: [SceneViewLocalLight]] = [:]
        if let localLights {
            for view in views {
                guard let lights = localLights.selected(in: view, maximumLights: maximumLightsPerView)
                else { return nil }
                if lights.isEmpty { continue }
                payload += keyBytes + lights.count * MemoryLayout<SceneViewLocalLight>.stride
                guard payload <= budget.maximumLogicalBytes else { return nil }
                selections[view.identifier] = lights
            }
        }
        var instanceIdentifiers = Set<SceneRenderIdentifier>()
        instanceIdentifiers.reserveCapacity(instances.count)
        for instance in instances where !instanceIdentifiers.insert(instance.identifier).inserted { return nil }

        self.frameIdentifier = frameIdentifier
        self.interpolationAlpha = interpolationAlpha
        self.views = views
        self.instances = instances
        self.lightsByView = selections
        self.atmospheres = atmospheres
        logicalElementByteCount = payload
    }
}
