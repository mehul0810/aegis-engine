import AegisCore
import AegisMetal
import Metal

/// Mutable mesh resources for the opt-in native scene. Draws and updates share the
/// main actor and the renderer's command queue.
@MainActor
package final class NativeStreetMeshStream {
    package enum ChangeResult: Equatable {
        case unchanged, added, evicted, stillReferenced, uploadFailed
        case rejected(StreetMeshReplacementSession.Rejection)
    }

    private let residency: StreetMeshReplacementSession
    private let streaming: NativeStreetScene.MeshStreaming
    package private(set) var lastChange: ChangeResult = .unchanged

    package init(renderer: StreetRenderer, layout: StreetLayout, table: SceneMeshResourceTable,
         streaming: NativeStreetScene.MeshStreaming) throws {
        self.streaming = streaming
        residency = try StreetMeshReplacementSession(renderer: renderer, layout: layout, table: table,
                                                       budgetBytes: streaming.budgetBytes)
    }

    package func advance(_ scene: NativeStreetSceneSession, input: NativeStreetSceneInput) -> NativeStreetSceneSession.AdvanceResult {
        lastChange = apply(streaming.nextChange(residency.installedHandles, scene.snapshot), holding: scene.snapshot)
        return scene.advance(input, installedMeshes: residency.installedHandles)
    }

    package var installedHandles: Set<SceneMeshResourceTable.Handle> { residency.installedHandles }

    package func logicalMeshBytesInUse() -> Int { residency.logicalBytesInUse() }

    func canSubmit() -> Bool { residency.canSubmit() }

    package func trackSubmission(_ command: any MTLCommandBuffer) throws {
        try residency.trackSubmission(command)
    }

    private func apply(_ change: NativeStreetScene.MeshStreaming.Change?,
                       holding snapshot: BoxSceneSnapshot) -> ChangeResult {
        do {
            switch change {
            case let .add(entry):
                try residency.addMesh(entry)
                return .added
            case let .evict(handle):
                if snapshot.meshPlacements?.contains(where: { $0.resource == handle }) == true {
                    return .stillReferenced
                }
                try residency.evictMesh(handle)
                return .evicted
            case nil:
                return .unchanged
            }
        } catch let rejection as StreetMeshReplacementSession.Rejection {
            return .rejected(rejection)
        } catch {
            return .uploadFailed
        }
    }
}
