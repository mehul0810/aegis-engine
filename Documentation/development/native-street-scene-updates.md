# Staged native street scene updates

The existing `NativeStreetScene` initializers accept a callback that returns a
snapshot or skinned frame. That callback runs before resource validation. If
it mutates game state and the session rejects its result, the session cannot
undo that mutation. Existing callbacks retain this behavior.

For new code, `NativeStreetScene.staging(meshTable:snapshot:manualMeshPreview:update:)`
accepts a `StageUpdate`. Compute a candidate and a game-owned next state
without publishing either. Return `StagedUpdate(snapshot:commit:)`; its
nonthrowing, synchronous main-actor commit publishes the game state only after
the session validates the candidate against the currently installed meshes.
Returning nil or referencing a missing resource runs no commit. The session
installs the accepted snapshot before calling commit and rejects reentrant
`advance` calls during staging and commit with `.alreadyUpdating`.

For example, a game can build an empty scene and stage a bounded camera move:

```swift
import AegisMetal
import AegisPlatform

@MainActor final class GameState { var offset: Float = 0 }
@MainActor func makeScene() -> NativeStreetScene? {
    guard let table = SceneMeshResourceTable([]),
          let initial = BoxSceneSnapshot(eye: [0, 1, 4], target: [0, 1, 0], boxes: []) else { return nil }
    let game = GameState()
    return NativeStreetScene.staging(meshTable: table, snapshot: initial) { current, input in
        let next = min(10, max(-10, game.offset + input.horizontal * Float(input.elapsedSeconds)))
        guard let candidate = BoxSceneSnapshot(eye: current.eye + [next - game.offset, 0, 0],
                                                target: current.target, boxes: current.boxes,
                                                meshPlacements: current.meshPlacements) else { return nil }
        return .init(snapshot: candidate) { game.offset = next }
    }
}
```

The factory returns nil when its initial scene or declared preview budget is
invalid. The scene retains the callback and its captured game state.

For skinned scenes, `stagingSkinned(meshTable:initialFrame:skin:update:)`
uses `StagedSkinnedUpdate(frame:commit:)`. It validates the mesh, skeleton,
pose and deformation palette before installing both snapshot and pose and
calling commit. `StagedSkinnedUpdate.holding(frame:commit:)` is for a
control-only change such as pause: it requires the identical accepted frame,
commits once and reports `.unchanged`. A different frame is rejected.

The stage closure must not publish game state, issue external effects, or
perform other work that needs rollback. The commit is not a storage
transaction: rendering, GPU execution, presentation and persistence happen
later and can fail. External effects require their own delivery protocol. A
rejected diagnostic replay input is consumed, not retried automatically. The
sample rig playback uses staged values and a holding commit for pause; it is
a diagnostic fixture, not independent game validation.

The public starter's older pinned revisions do not contain these factories.
Update a consumer's exact engine pin through its normal compatibility and
review workflow before using them. See [ADR 0260](../adr/0260-staged-native-scene-updates.md).
