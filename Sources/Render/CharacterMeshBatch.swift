import AegisCore

/// Serial CPU deformation reference for the existing SceneTraceRenderer or
/// static mesh registration. One stable mesh ID per actor, no shared mutable
/// geometry between actors with different playback state.
public enum CharacterMeshBatch {
    public enum Failure: Error, Equatable {
        case budget, invalidPose(actorID: UInt64)
    }

    /// Preflight aggregate geometry payload before invoking the existing
    /// skinning path. The caller owns GPU upload, renderer retirement and
    /// view-dependent history; no native frame-rate claim follows.
    public static func bake(_ snapshot: CharacterAnimationRoster.Snapshot,
                            maximumVertices: Int, maximumLogicalBytes: Int) throws -> [SceneRenderMesh] {
        guard (1...262_144).contains(maximumVertices),
              (1...(64 * 1024 * 1024)).contains(maximumLogicalBytes),
              snapshot.characters.count <= 64 else { throw Failure.budget }
        var vertices = maximumVertices
        var bytes = maximumLogicalBytes
        for character in snapshot.characters {
            let mesh = character.skin.mesh
            guard mesh.vertices.count <= vertices, mesh.logicalByteCount <= bytes else { throw Failure.budget }
            vertices -= mesh.vertices.count
            bytes -= mesh.logicalByteCount
        }
        return try snapshot.characters.map { character in
            do {
                return try SceneRenderMesh(identifier: character.meshIdentifier, skin: character.skin,
                                           pose: character.currentPose)
            } catch {
                throw Failure.invalidPose(actorID: character.actor.id)
            }
        }
    }
}
