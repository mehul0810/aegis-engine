import AegisCore
import Metal
import simd

public struct SceneSnapshotSkinLimits: Equatable, Sendable {
    public let maximumVertices: Int
    public let maximumJoints: Int

    /// Historical single-mesh lab ceiling (4,096 vertices, 256 joints).
    public static let lab = SceneSnapshotSkinLimits(maximumVertices: 4_096, maximumJoints: 256)
    /// Production hero-character ceiling (131,072 vertices, 256 joints).
    public static let hero = SceneSnapshotSkinLimits(maximumVertices: 131_072, maximumJoints: 256)

    public init(maximumVertices: Int, maximumJoints: Int) {
        self.maximumVertices = maximumVertices
        self.maximumJoints = maximumJoints
    }
}

/// A single pose stream on the snapshot renderer's serial encoding thread.
/// A temporal scaler can keep the identity of a generation, never a borrowed slot.
final class SceneSnapshotSkin {
    typealias Limits = SceneSnapshotSkinLimits

    final class Generation {}

    struct Sample {
        let identifier: SceneRenderIdentifier
        let generation: Generation
        let output: SkinDeformationPass.Output
        let previous: (any MTLBuffer)?
    }

    private struct Submission {
        let generation: Generation
        let slot: Int
        let vertices: any MTLBuffer
        let frame: SceneSnapshotFrame.Observation
    }

    let identifier: SceneRenderIdentifier
    private let pass: SkinDeformationPass
    private var extent: SIMD3<Float>

    func validateEdit(_ vertices: [SceneMesh.Vertex], policy: SceneMesh.TrianglePolicy = .standard,
                      preserveWinding: Bool = false, influences: [SkinBinding.Influences]? = nil) throws -> SIMD3<Float> {
        try pass.checkRestVertices(vertices, policy: policy, preserveWinding: preserveWinding, influences: influences)
    }

    func installEdit(_ vertices: [SceneMesh.Vertex], extent: SIMD3<Float>,
                     influences: [SkinBinding.Influences]? = nil) {
        pass.installRestVertices(vertices, influences: influences)
        self.extent = extent
        last = nil
    }
    private let deformation: StreetMeshSkin.Deformation
    private var last: Submission?
    var logicalBytes: Int { pass.logicalBufferBytes }

    init(identifier: SceneRenderIdentifier, binding: SkinBinding, deformation: StreetMeshSkin.Deformation,
         queue: any MTLCommandQueue, budgetBytes: Int, ledger: ResourceResidencyBudget?,
         limits: Limits = .lab) throws {
        guard limits.maximumVertices > 0, limits.maximumJoints > 0,
              binding.mesh.vertices.count <= limits.maximumVertices,
              binding.skeleton.joints.count <= limits.maximumJoints else {
            throw SceneSnapshotRendererError.invalidBudget
        }
        self.identifier = identifier
        self.deformation = deformation
        extent = binding.mesh.vertices.reduce(.zero) { simd_max($0, simd_abs($1.position)) }
        do {
            pass = try SkinDeformationPass(skin: binding, queue: queue, framesInFlight: 2,
                budgetBytes: budgetBytes, deformation: deformation, sharedBudget: ledger)
        } catch SkinDeformationPass.Rejection.invalidBudget {
            throw SceneSnapshotRendererError.invalidBudget
        } catch SkinDeformationPass.Rejection.invalidPose {
            throw SceneSnapshotRendererError.invalidPose
        }
    }

    // Keep the posed points within the snapshot scale validator's mesh-local
    // ±1024 m assumption. Leave a metre for floating-point rounding.
    func fitsMeshBounds(_ palette: [simd_float4x4], replacing newExtent: SIMD3<Float>? = nil) -> Bool {
        let extent = newExtent ?? self.extent
        switch deformation {
        case .linear:
            // Convex combinations of transformed points stay in the same box.
            return palette.allSatisfy { matrix in
                let a = simd_abs(matrix.columns.0) * extent.x + simd_abs(matrix.columns.1) * extent.y
                let b = simd_abs(matrix.columns.2) * extent.z + simd_abs(matrix.columns.3)
                return simd_reduce_max(a + b) <= 1023
            }
        case .rigidDualQuaternion:
            // The dominant influence bounds the real part's norm below by
            // 1/4. Translation is twice the normalized dual part at most.
            let radius = simd_length(extent)
            return palette.allSatisfy { radius + 8 * simd_length($0.columns.1) <= 1023 }
        }
    }

    func encode(_ pose: Skeleton.Pose, previous: Generation?, frame: SceneSnapshotFrame,
                command: any MTLCommandBuffer) throws -> Sample {
        // The current draw reads BOTH slots. Even the older slot must stay
        // untouched until that draw completes or its owner abandons it.
        var prior: (any MTLBuffer)?
        if let last, !last.frame.wasAbandoned {
            let status = last.frame.status
            guard status == .completed || status == .error else {
                throw SceneSnapshotRendererError.frameResourcesBusy
            }
            if status == .completed, previous === last.generation { prior = last.vertices }
        }
        let slot = last?.slot == 0 ? 1 : 0
        let output: SkinDeformationPass.Output
        do {
            output = try pass.encode(pose: pose, slot: slot, command: command,
                                     frame: frame.observation, accepts: { self.fitsMeshBounds($0) })
        } catch SkinDeformationPass.Rejection.invalidPose {
            throw SceneSnapshotRendererError.invalidPose
        }
        let generation = Generation()
        last = Submission(generation: generation, slot: slot, vertices: output.vertices, frame: frame.observation)
        return Sample(identifier: identifier, generation: generation, output: output, previous: prior)
    }
}
