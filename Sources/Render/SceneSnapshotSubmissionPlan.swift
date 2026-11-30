import AegisCore
import Foundation
import simd

public struct SceneRenderMesh: Sendable {
    public let identifier: SceneRenderIdentifier
    public let mesh: SceneMesh

    public init(identifier: SceneRenderIdentifier, mesh: SceneMesh) {
        self.identifier = identifier
        self.mesh = mesh
    }
}

public struct SceneSnapshotRendererBudget: Equatable, Sendable {
    public static let maximumMeshCount = 1_024
    public static let maximumInstanceCount = SceneRenderSnapshotBudget.maximumInstanceCount
    public static let maximumTextureCount = 16_384
    public static let maximumDrawCallCount = 16_384
    public static let maximumResourceBytes = 1_073_741_824

    public let maximumMeshes: Int
    public let maximumInstances: Int
    public let maximumTextures: Int
    public let maximumDrawCalls: Int
    /// Logical bytes in mesh buffers, texture mip texels and three in-flight transform buffers.
    /// Driver metadata and pipeline-state allocations are excluded.
    public let maximumResourceBytes: Int

    public static let standard = SceneSnapshotRendererBudget(
        maximumMeshes: 128,
        maximumInstances: 65_536,
        maximumResourceBytes: 256 * 1_024 * 1_024,
        maximumTextures: 2_048,
        maximumDrawCalls: 4_096
    )!

    public init?(maximumMeshes: Int, maximumInstances: Int, maximumResourceBytes: Int,
                 maximumTextures: Int = 2_048, maximumDrawCalls: Int = 4_096) {
        guard (1...Self.maximumMeshCount).contains(maximumMeshes),
              (0...Self.maximumInstanceCount).contains(maximumInstances),
              (0...Self.maximumTextureCount).contains(maximumTextures),
              (0...Self.maximumDrawCallCount).contains(maximumDrawCalls),
              (1...Self.maximumResourceBytes).contains(maximumResourceBytes) else { return nil }
        self.maximumMeshes = maximumMeshes
        self.maximumInstances = maximumInstances
        self.maximumTextures = maximumTextures
        self.maximumDrawCalls = maximumDrawCalls
        self.maximumResourceBytes = maximumResourceBytes
    }
}

public enum SceneSnapshotRendererError: Error, Equatable {
    case unavailable
    case invalidBudget
    case tooManyMeshes(actual: Int, limit: Int)
    case duplicateMeshIdentifier(UInt64)
    case tooManyInstances(actual: Int, limit: Int)
    case tooManyTextures(actual: Int, limit: Int)
    case tooManyDrawCalls(actual: Int, limit: Int)
    case unresolvedMesh(UInt64)
    case invalidView
    case invalidPose
    case invalidRenderTarget
    case incompatibleRenderTargetSet
    case incompatibleCommandBuffer
    case frameResourcesBusy
    case resourceBudgetExceeded(required: Int, limit: Int)
    case resourceAllocation
}

struct SceneSnapshotInstanceUniform: Equatable, Sendable {
    var origin: SIMD4<Float>
    var orientation: SIMD4<Float>
    var scale: SIMD4<Float>
}

struct SceneSnapshotCameraUniform: Sendable {
    var viewProjection: simd_float4x4
    var eye: SIMD4<Float>
    var lightPositionRange: SIMD4<Float>
    var lightColorIntensity: SIMD4<Float>
    var lightRegion: SIMD4<Float>
    var directionalLightDirection: SIMD4<Float>
    var directionalLightColorIntensity: SIMD4<Float>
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

struct SceneSnapshotSubmissionPlan {
    let view: SceneRenderView
    let camera: SceneSnapshotCameraUniform
    let instances: [SceneSnapshotInstanceUniform]
    let groups: [SceneSnapshotMeshGroup]
    let drawCalls: Int

    static func compile(snapshot: RenderSceneSnapshot, viewIdentifier: SceneRenderIdentifier,
                        layerMask: UInt64, resolvedMeshIdentifiers: Set<SceneRenderIdentifier>,
                        submeshCounts: [SceneRenderIdentifier: Int], maximumInstances: Int,
                        maximumDrawCalls: Int) throws -> Self {
        guard maximumInstances >= 0,
              snapshot.instances.count <= maximumInstances else {
            throw SceneSnapshotRendererError.tooManyInstances(actual: snapshot.instances.count,
                                                              limit: maximumInstances)
        }
        guard let view = snapshot.views.first(where: { $0.identifier == viewIdentifier }),
              let camera = SceneSnapshotCameraMath.uniform(for: view, alpha: snapshot.interpolationAlpha) else {
            throw SceneSnapshotRendererError.invalidView
        }

        struct Record {
            let instanceIdentifier: SceneRenderIdentifier
            let meshIdentifier: SceneRenderIdentifier
            let uniform: SceneSnapshotInstanceUniform
        }

        let visibleMask = view.visibilityMask & layerMask
        var records: [Record] = []
        if visibleMask != 0 {
            records.reserveCapacity(snapshot.instances.count)
            for instance in snapshot.instances where instance.visibilityMask & visibleMask != 0 {
                guard resolvedMeshIdentifiers.contains(instance.meshIdentifier) else {
                    throw SceneSnapshotRendererError.unresolvedMesh(instance.meshIdentifier.rawValue)
                }
                guard let pose = instance.pose(at: snapshot.interpolationAlpha),
                      let local = pose.localPosition(relativeTo: view.worldOrigin,
                                                     maximumAxisOffsetMeters: view.maximumAxisOffsetMeters) else {
                    throw SceneSnapshotRendererError.invalidPose
                }

                // Mesh vertices are bounded to ±1,024 m and pose scales to 1,000,000.
                // Reserve enough local headroom for any normalized 3D rotation before upload.
                let scale = max(abs(pose.scale.x), max(abs(pose.scale.y), abs(pose.scale.z)))
                let displacement = scale * 1_774
                guard displacement.isFinite,
                      abs(local.x) <= Float.greatestFiniteMagnitude - displacement,
                      abs(local.y) <= Float.greatestFiniteMagnitude - displacement,
                      abs(local.z) <= Float.greatestFiniteMagnitude - displacement else {
                    throw SceneSnapshotRendererError.invalidPose
                }

                let negativeScaleAxes = (pose.scale.x < 0 ? 1 : 0)
                    + (pose.scale.y < 0 ? 1 : 0)
                    + (pose.scale.z < 0 ? 1 : 0)
                let tangentHandedness: Float = negativeScaleAxes.isMultiple(of: 2) ? 1 : -1

                records.append(Record(
                    instanceIdentifier: instance.identifier,
                    meshIdentifier: instance.meshIdentifier,
                    uniform: SceneSnapshotInstanceUniform(
                        origin: SIMD4(local, 0),
                        orientation: pose.orientation.xyzw,
                        scale: SIMD4(pose.scale, tangentHandedness)
                    )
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

        return Self(view: view, camera: camera, instances: instanceUniforms, groups: groups,
                    drawCalls: drawCalls)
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
