import AegisCore
import simd

/// Binds one registered mesh to an opt-in pose stream. Every placement of that
/// handle uses the same pose when a skinned submission is encoded.
public struct StreetMeshSkin: Sendable {
    public enum Deformation: Sendable { case linear, rigidDualQuaternion }
    public let deformation: Deformation
    public let handle: SceneMeshResourceTable.Handle
    public let binding: SkinBinding
    public let framesInFlight: Int
    public let budgetBytes: Int
    private(set) var residencyBudget: ResourceResidencyBudget?

    /// Also charge the shared ledger for the deformation buffer set and
    /// temporary upload arrays. Each renderer admits its own set. The local
    /// buffer limit still applies. This excludes mesh-table and driver costs.
    public func withResidencyBudget(_ budget: ResourceResidencyBudget) -> Self {
        var copy = self
        copy.residencyBudget = budget
        return copy
    }
    /// Lab opt-in for per-primitive texture footprints on mapped skin draws.
    package var usesSurfaceGradients = false
    /// Tapered fringe strips with u across the strip and v towards the root.
    package var fiberMaterial: SceneMesh.MaterialHandle?
    package var diffusion: SkinDiffuseProfile?

    /// Mapped probe draws only. These roles are assigned by the caller,
    /// never inferred from the order or names of imported materials.
    /// Values match HumanFinish in Street.metal. Zero keeps standard shading.
    package enum Finish: UInt8, Sendable {
        case tissue = 1, cornea, hair, textile, moist
    }
    package var finishes: [SceneMesh.MaterialHandle: Finish] = [:]

    public init(handle: SceneMeshResourceTable.Handle, binding: SkinBinding,
                framesInFlight: Int, budgetBytes: Int) {
        self.init(handle: handle, binding: binding, framesInFlight: framesInFlight, budgetBytes: budgetBytes,
                  deformation: .linear)
    }

    public init(handle: SceneMeshResourceTable.Handle, binding: SkinBinding, framesInFlight: Int, budgetBytes: Int,
                deformation: Deformation) {
        self.deformation = deformation
        self.handle = handle
        self.binding = binding
        self.framesInFlight = framesInFlight
        self.budgetBytes = budgetBytes
    }
}

/// Either result acquires a deformation slot. Submit the command to release it.
public enum StreetSkinSubmissionResult: Equatable, Sendable {
    case sceneEncoded
    case deformationOnly
}

extension StreetMeshSkin.Deformation {
    /// Use the same admission in the native session and command encoder.
    /// Reject scale before acquiring a GPU slot, keeping the previous pose.
    package func palette(skin: SkinBinding, pose: Skeleton.Pose) -> [simd_float4x4]? {
        guard var matrices = skin.palette(for: pose) else { return nil }
        if self == .linear { return matrices }
        let one = SIMD3<Float>(repeating: 1)
        for i in matrices.indices {
            guard skin.skeleton.joints[i].restLocal.scale == one, pose.locals[i].scale == one else { return nil }
            let m = matrices[i], t = m.columns.3
            // Leave headroom for quaternion multiplication, normalization
            // and the four-weight sum on the GPU.
            let xyz = SIMD3(t.x,t.y,t.z)
            guard simd_reduce_max(simd_abs(xyz)) < Float.greatestFiniteMagnitude / 256 else { return nil }
            let rotation = simd_normalize(simd_quatf(m))
            guard simd_length_squared(rotation.vector).isFinite else { return nil }
            let dual = (simd_quatf(real: 0, imag: xyz) * rotation).vector * 0.5
            matrices[i] = simd_float4x4(columns: (rotation.vector, dual, .zero, .zero))
        }
        return matrices
    }
}
