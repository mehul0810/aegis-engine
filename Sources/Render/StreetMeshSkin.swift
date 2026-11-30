import AegisCore

/// Binds one registered mesh to an opt-in pose stream. Every placement of that
/// handle uses the same pose when a skinned submission is encoded.
public struct StreetMeshSkin: Sendable {
    public let handle: SceneMeshResourceTable.Handle
    public let binding: SkinBinding
    public let framesInFlight: Int
    public let budgetBytes: Int

    public init(handle: SceneMeshResourceTable.Handle, binding: SkinBinding,
                framesInFlight: Int, budgetBytes: Int) {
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
