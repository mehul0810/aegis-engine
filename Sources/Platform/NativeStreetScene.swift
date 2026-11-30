import AegisCore
import AegisMetal

/// A static explicit scene for the native street host. The host uploads its mesh resources
/// and uses its view instead of running the sample gameplay simulation.
public struct NativeStreetScene: Sendable {
    public let meshTable: SceneMeshResourceTable
    public let snapshot: BoxSceneSnapshot

    public init?(meshTable: SceneMeshResourceTable, snapshot: BoxSceneSnapshot) {
        let handles = Set(meshTable.entries.map(\.handle))
        guard snapshot.meshPlacements?.allSatisfy({ placement in
            placement.resource.map { handles.contains($0) } ?? false
        }) ?? true else { return nil }
        self.meshTable = meshTable
        self.snapshot = snapshot
    }
}

enum NativeStreetFrameInput {
    case gameplay(SceneSnapshot)
    case explicit(BoxSceneSnapshot)
}
