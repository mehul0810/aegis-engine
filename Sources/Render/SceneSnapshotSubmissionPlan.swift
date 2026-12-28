import AegisCore
import Foundation
import simd

public struct SceneRenderMesh: Sendable {
    public let identifier: SceneRenderIdentifier
    public let mesh: SceneMesh
    public let vertexTarget: SceneRenderIdentifier?

    // Package experiments only. No change to serialized material data.
    package enum Surface: Sendable {
        case standard
        case skin(SkinDiffuseProfile)
        case skinSet([SkinDiffuseProfile])
        /// One non-overlapping convex window shell viewed from outside.
        case glazing(absorption: Float)

        package var skinProfiles: [SkinDiffuseProfile] {
            switch self {
            case .skin(let profile): return [profile]
            case .skinSet(let profiles): return profiles
            default: return []
            }
        }

        package func skinProfile(for material: SceneMesh.MaterialHandle) -> SkinDiffuseProfile? {
            switch self {
            case .skin(let profile): return profile.material == material ? profile : nil
            case .skinSet(let profiles): return profiles.first { $0.material == material }
            default: return nil
            }
        }
    }
    package var surface: Surface = .standard

    public init(identifier: SceneRenderIdentifier, mesh: SceneMesh) {
        self.init(identifier: identifier, mesh: mesh, vertexTarget: nil)
    }

    /// Optional one-hop deformation between matching indexed meshes. The
    /// source supplies the material table. Both meshes stay resident.
    public init(identifier: SceneRenderIdentifier, mesh: SceneMesh, vertexTarget: SceneRenderIdentifier?) {
        self.identifier = identifier
        self.mesh = mesh
        self.vertexTarget = vertexTarget
    }
}

public struct SceneSnapshotRendererBudget: Equatable, Sendable {
    public static let maximumMeshCount = 4_096
    public static let maximumInstanceCount = SceneRenderSnapshotBudget.maximumInstanceCount
    public static let maximumTextureCount = 32_768
    public static let maximumDrawCallCount = 32_768
    public static let maximumResourceBytes = 4_294_967_296

    public let maximumMeshes: Int
    public let maximumInstances: Int
    public let maximumTextures: Int
    public let maximumDrawCalls: Int
    public let maximumRainStreaks: Int
    public let allowsGlazing: Bool
    /// Opt-in bound for separated reflective shells, including registered meshes.
    public let maximumGlazingShells: Int
    /// Logical bytes in mesh buffers, texture mip texels and three in-flight transform buffers.
    /// Driver metadata and pipeline-state allocations are excluded.
    public let maximumResourceBytes: Int

    /// Select this to charge temporary mesh packing and texture reduction.
    /// The deformation pass accounts for its own staging separately.
    public private(set) var chargesUploadStaging = false

    /// Requires a shared ledger. Its staging and aggregate limits gate
    /// mesh packing and texture reduction before device allocation.
    public func chargingUploadStaging() -> Self {
        var result = self
        result.chargesUploadStaging = true
        return result
    }

    public static let standard = SceneSnapshotRendererBudget(
        maximumMeshes: 128,
        maximumInstances: 65_536,
        maximumResourceBytes: 256 * 1_024 * 1_024,
        maximumTextures: 2_048,
        maximumDrawCalls: 4_096
    )!

    /// Higher-ceiling preset for AAA-scale districts with dense static/dynamic geometry
    /// and 2K–4K compressed texture sets (1 GiB logical renderer budget).
    public static let production = SceneSnapshotRendererBudget(
        maximumMeshes: 1_024,
        maximumInstances: 65_536,
        maximumResourceBytes: 1_073_741_824,
        maximumTextures: 16_384,
        maximumDrawCalls: 16_384
    )!

    public init?(maximumMeshes: Int, maximumInstances: Int, maximumResourceBytes: Int,
                 maximumTextures: Int = 2_048, maximumDrawCalls: Int = 4_096) {
        self.init(maximumMeshes: maximumMeshes, maximumInstances: maximumInstances,
                  maximumResourceBytes: maximumResourceBytes, maximumTextures: maximumTextures,
                  maximumDrawCalls: maximumDrawCalls, maximumRainStreaks: 0)
    }

    public init?(maximumMeshes: Int, maximumInstances: Int, maximumResourceBytes: Int,
                 maximumTextures: Int, maximumDrawCalls: Int, maximumRainStreaks: Int) {
        self.init(maximumMeshes: maximumMeshes, maximumInstances: maximumInstances, maximumResourceBytes: maximumResourceBytes,
                  maximumTextures: maximumTextures, maximumDrawCalls: maximumDrawCalls, maximumRainStreaks: maximumRainStreaks,
                  allowsGlazing: false)
    }

    public init?(maximumMeshes: Int, maximumInstances: Int, maximumResourceBytes: Int,
                 maximumTextures: Int, maximumDrawCalls: Int, maximumRainStreaks: Int, allowsGlazing: Bool, maximumGlazingShells: Int = 1) {
        guard (1...8).contains(maximumGlazingShells) else { return nil }
        self.maximumGlazingShells = maximumGlazingShells
        self.allowsGlazing = allowsGlazing
        guard (0...SceneRainVolume.maximumStreaks).contains(maximumRainStreaks),
              (1...Self.maximumMeshCount).contains(maximumMeshes),
              (0...Self.maximumInstanceCount).contains(maximumInstances),
              (0...Self.maximumTextureCount).contains(maximumTextures),
              (0...Self.maximumDrawCallCount).contains(maximumDrawCalls),
              (1...Self.maximumResourceBytes).contains(maximumResourceBytes) else { return nil }
        self.maximumMeshes = maximumMeshes
        self.maximumInstances = maximumInstances
        self.maximumTextures = maximumTextures
        self.maximumDrawCalls = maximumDrawCalls
        self.maximumRainStreaks = maximumRainStreaks
        self.maximumResourceBytes = maximumResourceBytes
    }
}

/// One game-authored geometric level for a logical scene mesh.
/// The error is measured in the level mesh's local units and is scaled by the instance transform.
public struct SceneRenderLODLevel: Equatable, Sendable {
    public static let maximumGeometricErrorMeters: Float = 4_096

    public let meshIdentifier: SceneRenderIdentifier
    public let geometricErrorMeters: Float

    public init?(meshIdentifier: SceneRenderIdentifier, geometricErrorMeters: Float) {
        guard geometricErrorMeters.isFinite,
              (0...Self.maximumGeometricErrorMeters).contains(geometricErrorMeters) else { return nil }
        self.meshIdentifier = meshIdentifier
        self.geometricErrorMeters = geometricErrorMeters
    }
}

/// Game-authored levels for one logical mesh, ordered from full detail to coarsest.
/// Level zero must use the group's identifier and have zero error. Later levels must
/// use distinct registered meshes with strictly increasing geometric error.
public struct SceneRenderLODGroup: Equatable, Sendable {
    public static let maximumLevelCount = 8
    public static let maximumGroupCount = SceneSnapshotRendererBudget.maximumMeshCount / 2

    public let identifier: SceneRenderIdentifier
    public let levels: [SceneRenderLODLevel]

    public init?(identifier: SceneRenderIdentifier, levels: [SceneRenderLODLevel]) {
        guard (2...Self.maximumLevelCount).contains(levels.count),
              levels[0].meshIdentifier == identifier,
              levels[0].geometricErrorMeters == 0 else { return nil }
        var meshIdentifiers = Set<SceneRenderIdentifier>()
        meshIdentifiers.reserveCapacity(levels.count)
        var previousError: Float = -1
        for (index, level) in levels.enumerated() {
            guard meshIdentifiers.insert(level.meshIdentifier).inserted,
                  level.geometricErrorMeters > previousError,
                  index == 0 || level.geometricErrorMeters > 0 else { return nil }
            previousError = level.geometricErrorMeters
        }
        self.identifier = identifier
        self.levels = levels
    }
}

public enum SceneSnapshotRendererError: Error, Equatable {
    case unavailable
    case invalidBudget
    case tooManyMeshes(actual: Int, limit: Int)
    case duplicateMeshIdentifier(UInt64)
    case invalidLODConfiguration
    case invalidLODPolicy
    case invalidFrustumCullingBounds
    case tooManyInstances(actual: Int, limit: Int)
    case tooManyTextures(actual: Int, limit: Int)
    case tooManyDrawCalls(actual: Int, limit: Int)
    case unresolvedMesh(UInt64)
    case invalidView
    case invalidPose
    case invalidRenderTarget
    case incompatibleRenderTargetSet
    case incompatibleCommandBuffer
    case incompatibleFrame
    case frameTerminated
    case frameResourcesBusy
    case resourceBudgetExceeded(required: Int, limit: Int)
    case resourceAllocation
}

struct SceneSnapshotInstanceUniform: Equatable, Sendable {
    var origin: SIMD4<Float>
    var orientation: SIMD4<Float>
    var scale: SIMD4<Float>
}

extension SceneSnapshotInstanceUniform {
    init(pose: SceneRenderPose, local: SIMD3<Float>, blend: Float) {
        let negativeScaleAxes = (pose.scale.x < 0 ? 1 : 0)
            + (pose.scale.y < 0 ? 1 : 0)
            + (pose.scale.z < 0 ? 1 : 0)
        let tangentHandedness: Float = negativeScaleAxes.isMultiple(of: 2) ? 1 : -1
        self.init(origin: SIMD4(local, blend), orientation: pose.orientation.xyzw,
                  scale: SIMD4(pose.scale, tangentHandedness))
    }
}

struct SceneSnapshotCameraUniform: Sendable {
    var viewProjection: simd_float4x4
    var eye: SIMD4<Float>
    var lightPositionRange: SIMD4<Float>
    var lightColorIntensity: SIMD4<Float>
    var lightRegion: SIMD4<Float>
    var directionalLightDirection: SIMD4<Float>
    var directionalLightColorIntensity: SIMD4<Float>
    var textureFootprintScale: SIMD4<Float> = [1, 1, 0, 0]

    func rasterized(jitter: SIMD2<Float>, width: Int, height: Int) -> Self {
        guard jitter != .zero else { return self }
        var shift = matrix_identity_float4x4
        shift.columns.3.x = 2 * jitter.x / Float(width)
        shift.columns.3.y = -2 * jitter.y / Float(height)
        var camera = self
        camera.viewProjection = shift * viewProjection
        return camera
    }
}

/// Completion handlers may release slots on GPU callback queues; all mutable state is lock-protected.
final class SceneSnapshotFrameSlotPool: @unchecked Sendable {
    private let lock = NSLock()
    private var available: [Int]
    private var leased: Set<Int> = []

    init(count: Int) {
        available = Array((0..<max(0, count)).reversed())
        leased.reserveCapacity(available.count)
    }

    func acquire() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = available.popLast() else { return nil }
        leased.insert(index)
        return index
    }

    func release(_ index: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard leased.remove(index) != nil else { return }
        available.append(index)
    }
}

struct SceneSnapshotMeshGroup: Equatable, Sendable {
    let meshIdentifier: SceneRenderIdentifier
    let instanceRange: Range<Int>
}

struct SceneSnapshotLODGroupConfiguration {
    let levels: [SceneRenderLODLevel]
    /// A sphere centered on the logical mesh pivot that contains every LOD level.
    let conservativeRadiusMeters: Double

    static func resolve(
        _ groups: [SceneRenderLODGroup], meshBounds: [SceneRenderIdentifier: Double]
    ) throws -> [SceneRenderIdentifier: Self] {
        guard groups.count <= SceneRenderLODGroup.maximumGroupCount else {
            throw SceneSnapshotRendererError.invalidLODConfiguration
        }
        var resolved: [SceneRenderIdentifier: Self] = [:]
        resolved.reserveCapacity(groups.count)
        for group in groups {
            guard resolved[group.identifier] == nil,
                  (2...SceneRenderLODGroup.maximumLevelCount).contains(group.levels.count),
                  group.levels.first?.meshIdentifier == group.identifier,
                  group.levels.first?.geometricErrorMeters == 0 else {
                throw SceneSnapshotRendererError.invalidLODConfiguration
            }
            var levelIdentifiers = Set<SceneRenderIdentifier>()
            var previousError: Float = -1
            var conservativeRadius = 0.0
            for (index, level) in group.levels.enumerated() {
                guard levelIdentifiers.insert(level.meshIdentifier).inserted,
                      level.geometricErrorMeters.isFinite,
                      (0...SceneRenderLODLevel.maximumGeometricErrorMeters).contains(level.geometricErrorMeters),
                      level.geometricErrorMeters > previousError,
                      index == 0 || level.geometricErrorMeters > 0,
                      let radius = meshBounds[level.meshIdentifier], radius.isFinite, radius >= 0 else {
                    throw SceneSnapshotRendererError.invalidLODConfiguration
                }
                conservativeRadius = max(conservativeRadius, radius)
                previousError = level.geometricErrorMeters
            }
            resolved[group.identifier] = Self(levels: group.levels,
                                               conservativeRadiusMeters: conservativeRadius)
        }
        return resolved
    }
}

/// Conservative clip-space frustum tests for mesh-pivot-centered spheres.
/// The planes use Metal's depth interval, 0...w, and stay unnormalized so their
/// support radius can be evaluated directly from the projection matrix.
struct SceneSnapshotCameraFrustum {
    private struct Plane {
        let normal: SIMD3<Double>
        let distance: Double
        let normalLength: Double

        let projectionScale: SIMD4<Double>

        init(_ first: SIMD4<Double>, _ second: SIMD4<Double> = .zero) {
            let coefficients = first + second
            projectionScale = simd_abs(first) + simd_abs(second)
            normal = SIMD3(coefficients.x, coefficients.y, coefficients.z)
            distance = coefficients.w
            normalLength = simd_length(normal)
        }

        private func intersects(center: SIMD3<Double>, supportRadius: Double, extent: SIMD3<Double>) -> Bool {
            let signedDistance = simd_dot(normal, center) + distance
            guard signedDistance.isFinite, supportRadius.isFinite else { return true }
            if signedDistance + supportRadius >= 0 { return true }
            // Float clip coordinates round separately before comparison.
            // In particular, subtracting Z from W can hide both row scales.
            let bounds = SIMD4(simd_abs(center) + extent, 1)
            let tolerance = max(1, simd_dot(projectionScale, bounds)) * Double(Float.ulpOfOne) * 16
            return signedDistance + supportRadius >= -tolerance
        }

        func intersectsSphere(center: SIMD3<Double>, radius: Double) -> Bool {
            intersects(center: center, supportRadius: normalLength * radius, extent: .init(repeating: radius))
        }

        func intersectsAABB(center: SIMD3<Double>, halfExtent: SIMD3<Double>) -> Bool {
            intersects(center: center, supportRadius: simd_dot(simd_abs(normal), halfExtent), extent: halfExtent)
        }
    }

    private let left: Plane
    private let right: Plane
    private let bottom: Plane
    private let top: Plane
    private let near: Plane
    private let far: Plane

    init(viewProjection: simd_float4x4) {
        let columns = viewProjection.columns
        let row0 = SIMD4<Double>(Double(columns.0.x), Double(columns.1.x),
                                 Double(columns.2.x), Double(columns.3.x))
        let row1 = SIMD4<Double>(Double(columns.0.y), Double(columns.1.y),
                                 Double(columns.2.y), Double(columns.3.y))
        let row2 = SIMD4<Double>(Double(columns.0.z), Double(columns.1.z),
                                 Double(columns.2.z), Double(columns.3.z))
        let row3 = SIMD4<Double>(Double(columns.0.w), Double(columns.1.w),
                                 Double(columns.2.w), Double(columns.3.w))
        left = Plane(row3, row0)
        right = Plane(row3, -row0)
        bottom = Plane(row3, row1)
        top = Plane(row3, -row1)
        near = Plane(row2)
        far = Plane(row3, -row2)
    }

    func intersectsSphere(center: SIMD3<Float>, radiusMeters: Double) -> Bool {
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite,
              radiusMeters.isFinite, radiusMeters >= 0 else { return true }
        let center = SIMD3<Double>(Double(center.x), Double(center.y), Double(center.z))
        return left.intersectsSphere(center: center, radius: radiusMeters)
            && right.intersectsSphere(center: center, radius: radiusMeters)
            && bottom.intersectsSphere(center: center, radius: radiusMeters)
            && top.intersectsSphere(center: center, radius: radiusMeters)
            && near.intersectsSphere(center: center, radius: radiusMeters)
            && far.intersectsSphere(center: center, radius: radiusMeters)
    }

    /// Conservative hierarchy-node test for an axis-aligned box in the same
    /// view-relative coordinates as the reference sphere scan.
    func intersectsAABB(center: SIMD3<Double>, halfExtent: SIMD3<Double>) -> Bool {
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite,
              halfExtent.x.isFinite, halfExtent.y.isFinite, halfExtent.z.isFinite,
              halfExtent.x >= 0, halfExtent.y >= 0, halfExtent.z >= 0 else { return true }
        return left.intersectsAABB(center: center, halfExtent: halfExtent)
            && right.intersectsAABB(center: center, halfExtent: halfExtent)
            && bottom.intersectsAABB(center: center, halfExtent: halfExtent)
            && top.intersectsAABB(center: center, halfExtent: halfExtent)
            && near.intersectsAABB(center: center, halfExtent: halfExtent)
            && far.intersectsAABB(center: center, halfExtent: halfExtent)
    }
}

struct SceneLODHistoryKey: Hashable {
    let instance: SceneRenderIdentifier
    let entity: SceneRenderIdentifier
    let mesh: SceneRenderIdentifier
}

struct SceneSnapshotSubmissionPlan {
    let lodSelections: [SceneLODHistoryKey: SceneRenderIdentifier]
    let view: SceneRenderView
    let camera: SceneSnapshotCameraUniform
    let environment: SceneSnapshotEnvironment
    let instances: [SceneSnapshotInstanceUniform]
    let groups: [SceneSnapshotMeshGroup]
    let drawCalls: Int
    let usedCameraIndex: Bool

    // Leave room for a rotated mesh with vertices bounded to ±1,024 metres.
    static func validatedScale(_ pose: SceneRenderPose, local: SIMD3<Float>) -> Float? {
        let scale = max(abs(pose.scale.x), max(abs(pose.scale.y), abs(pose.scale.z)))
        let displacement = scale * 1_774
        guard displacement.isFinite,
              abs(local.x) <= Float.greatestFiniteMagnitude - displacement,
              abs(local.y) <= Float.greatestFiniteMagnitude - displacement,
              abs(local.z) <= Float.greatestFiniteMagnitude - displacement else { return nil }
        return scale
    }

    static func compile(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                        layerMask: UInt64, resolvedMeshIdentifiers: Set<SceneRenderIdentifier>,
                        submeshCounts: [SceneRenderIdentifier: Int], maximumInstances: Int,
                        maximumDrawCalls: Int,
                        blendSources: Set<SceneRenderIdentifier> = [],
                        lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration] = [:],
                        maximumProjectedErrorPixels: Float? = nil,
                        lodPolicy: SceneSnapshotLODSelectionPolicy? = nil,
                        previousSelections: [SceneLODHistoryKey: SceneRenderIdentifier] = [:],
                        meshBoundingRadii: [SceneRenderIdentifier: Double] = [:],
                        cameraFrustumCullingEnabled: Bool = false,
                        cameraIndex: SceneSnapshotCameraIndex? = nil,
                        rendererIdentity: SceneSnapshotRendererIdentity? = nil,
                        viewportWidth: Int? = nil,
                        viewportHeight: Int = 1) throws -> Self {
        guard viewportHeight > 0, viewportWidth.map({ $0 > 0 }) ?? true,
              maximumProjectedErrorPixels.map({ $0.isFinite && (0...64).contains($0) }) ?? true else {
            throw SceneSnapshotRendererError.invalidLODPolicy
        }
        guard maximumInstances >= 0,
              snapshot.instances.count <= maximumInstances else {
            throw SceneSnapshotRendererError.tooManyInstances(actual: snapshot.instances.count,
                                                              limit: maximumInstances)
        }
        guard let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }),
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: snapshot.interpolationAlpha) else {
            throw SceneSnapshotRendererError.invalidView
        }
        let frustum = cameraFrustumCullingEnabled
            ? SceneSnapshotCameraFrustum(viewProjection: camera.viewProjection) : nil

        struct Record {
            let instanceIdentifier: SceneRenderIdentifier
            let meshIdentifier: SceneRenderIdentifier
            let uniform: SceneSnapshotInstanceUniform
        }

        let visibleMask = view.visibilityMask & layerMask
        let lodProjection: (focalPixels: Double, halfFOVTangent: Double, aspectRatio: Double)?
        if let maximumProjectedErrorPixels, maximumProjectedErrorPixels > 0 {
            let halfFOVTangent = tan(Double(view.projection.verticalFieldOfViewRadians) * 0.5)
            let aspectRatio = Double(view.projection.aspectRatio)
            let verticalFocalPixels = Double(viewportHeight) / (2 * halfFOVTangent)
            let horizontalFocalPixels = viewportWidth.map {
                Double($0) / (2 * halfFOVTangent * aspectRatio)
            } ?? verticalFocalPixels
            let focalPixels = max(verticalFocalPixels, horizontalFocalPixels)
            lodProjection = halfFOVTangent.isFinite && halfFOVTangent > 0
                && aspectRatio.isFinite && aspectRatio > 0
                && focalPixels.isFinite && focalPixels > 0
                ? (focalPixels, halfFOVTangent, aspectRatio) : nil
        } else {
            lodProjection = nil
        }
        var selections: [SceneLODHistoryKey: SceneRenderIdentifier] = [:]
        var records: [Record] = []
        var usedCameraIndex = false
        if visibleMask != 0 {
            let candidates: [Int]?
            if let frustum, let cameraIndex, let rendererIdentity,
               cameraIndex.matches(snapshot, view: view, renderer: rendererIdentity) {
                candidates = cameraIndex.query(frustum).sourceIndices
                usedCameraIndex = true
            } else {
                candidates = nil
            }
            let count = candidates?.count ?? snapshot.instances.count
            records.reserveCapacity(count)
            for offset in 0..<count {
                let instance = snapshot.instances[candidates?[offset] ?? offset]
                guard instance.visibilityMask & visibleMask != 0 else { continue }
                guard resolvedMeshIdentifiers.contains(instance.meshIdentifier) else {
                    throw SceneSnapshotRendererError.unresolvedMesh(instance.meshIdentifier.rawValue)
                }
                guard instance.vertexBlend == 0 || blendSources.contains(instance.meshIdentifier) else {
                    throw SceneSnapshotRendererError.invalidPose
                }
                guard let pose = instance.pose(at: snapshot.interpolationAlpha),
                      let local = pose.localPosition(relativeTo: view.worldOrigin,
                                                     maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else {
                    throw SceneSnapshotRendererError.invalidPose
                }

                guard let scale = validatedScale(pose, local: local) else {
                    throw SceneSnapshotRendererError.invalidPose
                }

                if let frustum, candidates == nil {
                    let radius = lodGroups[instance.meshIdentifier]?.conservativeRadiusMeters
                        ?? meshBoundingRadii[instance.meshIdentifier]
                    guard let radius, radius.isFinite, radius >= 0 else {
                        throw SceneSnapshotRendererError.invalidFrustumCullingBounds
                    }
                    if !frustum.intersectsSphere(center: local, radiusMeters: radius * Double(scale)) {
                        continue
                    }
                }

                let key = SceneLODHistoryKey(instance: instance.identifier, entity: instance.entityIdentifier,
                                             mesh: instance.meshIdentifier)
                let physicalMeshIdentifier = Self.selectedMeshIdentifier(
                    logicalIdentifier: instance.meshIdentifier, pose: pose, localPosition: local,
                    camera: camera, projection: lodProjection,
                    minimumCameraDepth: Double(view.projection.nearPlaneMeters),
                    maximumProjectedErrorPixels: maximumProjectedErrorPixels, lodGroups: lodGroups,
                    policy: lodPolicy, previous: lodPolicy == nil ? nil : previousSelections[key]
                )
                if lodPolicy != nil, lodGroups[instance.meshIdentifier] != nil {
                    selections[key] = physicalMeshIdentifier
                }

                records.append(Record(
                    instanceIdentifier: instance.identifier,
                    meshIdentifier: physicalMeshIdentifier,
                    uniform: SceneSnapshotInstanceUniform(pose: pose, local: local, blend: instance.vertexBlend)
                ))
            }
        }

        records.sort {
            if $0.meshIdentifier.rawValue != $1.meshIdentifier.rawValue {
                return $0.meshIdentifier.rawValue < $1.meshIdentifier.rawValue
            }
            return $0.instanceIdentifier.rawValue < $1.instanceIdentifier.rawValue
        }

        var instanceUniforms: [SceneSnapshotInstanceUniform] = []
        instanceUniforms.reserveCapacity(records.count)
        var groups: [SceneSnapshotMeshGroup] = []
        groups.reserveCapacity(min(records.count, resolvedMeshIdentifiers.count))
        var rangeStart = 0
        while rangeStart < records.count {
            let meshIdentifier = records[rangeStart].meshIdentifier
            var rangeEnd = rangeStart + 1
            while rangeEnd < records.count, records[rangeEnd].meshIdentifier == meshIdentifier {
                rangeEnd += 1
            }
            groups.append(SceneSnapshotMeshGroup(meshIdentifier: meshIdentifier,
                                                 instanceRange: rangeStart..<rangeEnd))
            for record in records[rangeStart..<rangeEnd] { instanceUniforms.append(record.uniform) }
            rangeStart = rangeEnd
        }

        var drawCalls = 0
        for group in groups {
            guard let count = submeshCounts[group.meshIdentifier] else {
                throw SceneSnapshotRendererError.unresolvedMesh(group.meshIdentifier.rawValue)
            }
            let (next, overflow) = drawCalls.addingReportingOverflow(count)
            guard !overflow else { throw SceneSnapshotRendererError.tooManyDrawCalls(actual: Int.max,
                                                                                      limit: maximumDrawCalls) }
            drawCalls = next
            guard drawCalls <= maximumDrawCalls else {
                throw SceneSnapshotRendererError.tooManyDrawCalls(actual: drawCalls, limit: maximumDrawCalls)
            }
        }

        let environment = try SceneSnapshotEnvironment(snapshot: snapshot, view: view, layerMask: layerMask,
                                                       frustum: frustum)
        return Self(lodSelections: selections, view: view, camera: camera, environment: environment,
                    instances: instanceUniforms, groups: groups, drawCalls: drawCalls,
                    usedCameraIndex: usedCameraIndex)
    }

    private static func selectedMeshIdentifier(
        logicalIdentifier: SceneRenderIdentifier, pose: SceneRenderPose, localPosition: SIMD3<Float>,
        camera: SceneSnapshotCameraUniform,
        projection: (focalPixels: Double, halfFOVTangent: Double, aspectRatio: Double)?,
        minimumCameraDepth: Double,
        maximumProjectedErrorPixels: Float?,
        lodGroups: [SceneRenderIdentifier: SceneSnapshotLODGroupConfiguration],
        policy: SceneSnapshotLODSelectionPolicy?, previous: SceneRenderIdentifier?
    ) -> SceneRenderIdentifier {
        guard let maximumProjectedErrorPixels,
              let group = lodGroups[logicalIdentifier] else { return logicalIdentifier }
        let fullDetailIdentifier = group.levels[0].meshIdentifier
        guard maximumProjectedErrorPixels > 0 else { return fullDetailIdentifier }
        guard let projection else { return fullDetailIdentifier }

        let clip = camera.viewProjection * SIMD4<Float>(localPosition, 1)
        let cameraDepth = Double(clip.w)
        let cameraPoint = SIMD3(
            Double(clip.x) * projection.halfFOVTangent * projection.aspectRatio,
            Double(clip.y) * projection.halfFOVTangent,
            cameraDepth
        )
        let largestScale = Double(max(abs(pose.scale.x), max(abs(pose.scale.y), abs(pose.scale.z))))
        let roundoffSafety = 1 + Double(Float.ulpOfOne) * 32
        let uninflatedRadius = group.conservativeRadiusMeters * largestScale
        let cameraPositionMagnitude = max(abs(Double(camera.eye.x)),
                                          max(abs(Double(camera.eye.y)), abs(Double(camera.eye.z))))
        let instancePositionMagnitude = abs(Double(localPosition.x))
            + abs(Double(localPosition.y)) + abs(Double(localPosition.z))
        let coordinateMagnitude = max(1, instancePositionMagnitude + cameraPositionMagnitude + uninflatedRadius)
        // gamma(32) bounds a chain of at most 32 Float roundings. The factor 16 bounds
        // intermediate magnitudes for the normalized-quaternion vertex transform and the
        // four-term camera transform. FMA reduces the operation count; it does not increase
        // this standard round-to-nearest error bound. Separate copies cover the planner
        // center and enclosing sphere, then the full and coarse transformed vertices.
        let unitRoundoff = Double(Float.ulpOfOne) * 0.5
        let gamma = 32 * unitRoundoff / (1 - 32 * unitRoundoff)
        let transformRoundoffMeters = 16 * gamma * coordinateMagnitude
        let radius = uninflatedRadius * roundoffSafety + 2 * transformRoundoffMeters
        let nearestDepth = cameraDepth - radius
        let maximumHorizontalDistance = sqrt(cameraPoint.x * cameraPoint.x + cameraPoint.y * cameraPoint.y) + radius
        guard cameraDepth.isFinite, cameraPoint.x.isFinite, cameraPoint.y.isFinite,
              largestScale.isFinite, coordinateMagnitude.isFinite, transformRoundoffMeters.isFinite,
              radius.isFinite, nearestDepth.isFinite,
              nearestDepth >= minimumCameraDepth,
              maximumHorizontalDistance.isFinite else { return fullDetailIdentifier }

        var selected = fullDetailIdentifier
        let previousLevel = previous.flatMap { id in group.levels.firstIndex { $0.meshIdentifier == id } }
        for (index, level) in group.levels.enumerated().dropFirst() {
            let geometricError = Double(level.geometricErrorMeters) * largestScale
                + 2 * transformRoundoffMeters
            let nearestCoarseDepth = nearestDepth - geometricError
            guard geometricError.isFinite, nearestCoarseDepth.isFinite,
                  nearestCoarseDepth >= minimumCameraDepth else { return fullDetailIdentifier }
            // For perspective projection, the exact finite difference is bounded by
            // f * error * |p| / (depth * (depth - error)). At depth D, `maximumHorizontalDistance`
            // bounds hypot(p.x, p.y), and this ratio decreases as D increases, so its
            // maximum occurs at nearestDepth. Float operation error is already included
            // in the inflated radius and effective geometric error above.
            let denominator = nearestDepth * nearestCoarseDepth
            guard denominator.isFinite, denominator > 0 else { return fullDetailIdentifier }
            let maximumPositionDistance = sqrt(nearestDepth * nearestDepth
                                               + maximumHorizontalDistance * maximumHorizontalDistance)
            guard maximumPositionDistance.isFinite else { return fullDetailIdentifier }
            let projectedError = projection.focalPixels * geometricError
                * maximumPositionDistance / denominator * roundoffSafety
            guard projectedError.isFinite else { return fullDetailIdentifier }
            let limit = policy?.threshold(for: index, previousLevel: previousLevel)
                ?? Double(maximumProjectedErrorPixels)
            if projectedError <= limit {
                selected = level.meshIdentifier
            } else {
                break
            }
        }
        return selected
    }
}

enum SceneSnapshotCameraMath {
    static func uniform(for view: SceneRenderView, alpha: Float) -> SceneSnapshotCameraUniform? {
        guard let pose = view.cameraPose(at: alpha),
              let eye = pose.position.relative(to: view.worldOrigin,
                                               maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else { return nil }

        let orientation = pose.orientation.xyzw
        let right = rotate([1, 0, 0], by: orientation)
        let up = rotate([0, 1, 0], by: orientation)
        let back = rotate([0, 0, 1], by: orientation)
        let viewMatrix = simd_float4x4(columns: (
            [right.x, up.x, back.x, 0],
            [right.y, up.y, back.y, 0],
            [right.z, up.z, back.z, 0],
            [-simd_dot(right, eye), -simd_dot(up, eye), -simd_dot(back, eye), 1]
        ))

        let projection = view.projection
        let y = 1 / tan(projection.verticalFieldOfViewRadians * 0.5)
        let depth = projection.farPlaneMeters / (projection.nearPlaneMeters - projection.farPlaneMeters)
        let projectionMatrix = simd_float4x4(columns: (
            [y / projection.aspectRatio, 0, 0, 0],
            [0, y, 0, 0],
            [0, 0, depth, -1],
            [0, 0, projection.nearPlaneMeters * depth, 0]
        ))
        let viewProjection = projectionMatrix * viewMatrix
        guard isFinite(viewProjection) else { return nil }
        let directionalLight = view.directionalLight
        return SceneSnapshotCameraUniform(viewProjection: viewProjection, eye: SIMD4(eye, 1),
                                          lightPositionRange: .zero, lightColorIntensity: .zero,
                                          lightRegion: .zero,
                                          directionalLightDirection: SIMD4(directionalLight?.directionTowardLight ?? .zero,
                                                                            directionalLight == nil ? 0 : 1),
                                          directionalLightColorIntensity: SIMD4(directionalLight?.linearColor ?? .zero,
                                                                                  directionalLight?.intensity ?? 0))
    }

    static func rotate(_ value: SIMD3<Float>, by orientation: SIMD4<Float>) -> SIMD3<Float> {
        let vector = SIMD3(orientation.x, orientation.y, orientation.z)
        return value + 2 * simd_cross(vector, simd_cross(vector, value) + orientation.w * value)
    }

    private static func isFinite(_ matrix: simd_float4x4) -> Bool {
        [matrix.columns.0, matrix.columns.1, matrix.columns.2, matrix.columns.3].allSatisfy { column in
            column.x.isFinite && column.y.isFinite && column.z.isFinite && column.w.isFinite
        }
    }
}
