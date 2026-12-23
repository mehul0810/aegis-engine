# Public API inventory for a pinned starter

This inventory covers consumer-facing entry points relevant to issue #15 at AEGIS revision `2cdcd8c67bb85409ca438e5fcab95becafdf4c3c`. SwiftPM exports five libraries and the `aegis-demo` and `aegis-benchmark` lab executables at that revision. Each consumer builds against the APIs in its own lockfile. The project has no cross-revision source, ABI or save compatibility guarantee. See the [manifest](../../Package.swift) and [capability registry](../../CAPABILITIES.json).

Later revisions add [opt-in staged native scene updates](native-street-scene-updates.md).
They are not available at the older pin described in this inventory.

| Public product | Entry points relevant to game authors | Boundary and evidence |
| --- | --- | --- |
| AegisCore | `SceneDocument.decode`, `makeSnapshot(frameIdentifier:interpolationAlpha:)`, `RenderSceneSnapshot` | Static scene JSON uses `schemaVersion: 1` and game-owned mesh IDs. The decoder caps input at 4 MiB, 16 views and 4,096 instances. The game owns asset lookup, scene selection and transitions. [Decoder](../../Sources/Core/SceneDocument.swift) and [tests](../../Tests/Unit/SceneDocumentTests.swift) |
| AegisAssets | `StaticMeshPack.read(from:)`, `SceneMeshAssetCatalog` | The pinned panel sample supplies two original JSON v5 meshes. The separate scene-document probe resolves IDs within game-selected budgets. The panel's scene JSON and Core's SceneDocument have different schemas. [Loader](../../Sources/Assets/StaticMeshPack.swift) and [scene probe](../../Examples/SceneDocumentConsumer/README.md) |
| AegisMetal | `SceneMeshResourceTable`, `BoxSceneSnapshot`, `SceneSnapshotRenderer` | The panel sample registers meshes and submits box/mesh snapshots through the native host. The separate scene-document probe uses the generic renderer. Neither representation is a save format. [Resource table](../../Sources/Render/SceneMeshResourceTable.swift) and [renderer](../../Sources/Render/SceneSnapshotRenderer.swift) |
| AegisPlatform | `NativeStreetSceneInput`, `NativeStreetScene.Update`, `NativeStreetSceneSession.advance` | The host supplies elapsed time, axes, action and reset. A consumer callback decides how the state changes and can return a replacement snapshot. Headless checks can drive that same callback. Device mapping and remapping remain with #34. [Session](../../Sources/Platform/NativeStreetScene.swift) and [panel example](../../Samples/PinnedScene/Sources/PinnedScene/main.swift) |
| AegisPhysics | `PhysicsWorld`, body and character handles | Available at the inventory revision. Neither starter needs it for this check. Physics handles refer to live world objects. The public wrapper and its tests define the available operations. [Wrapper](../../Sources/Physics/Swift/PhysicsWorld.swift) and [tests](../../Tests/Physics/PhysicsWorldTests.swift) |

## Interaction and checkpoint ownership

The game decides what an action means, when it succeeds, and how to rebuild its scene from saved facts. In PinnedScene one action near the panel sets `completed`. The same action at the start or after completion leaves the state unchanged. The [standalone smoke](../../Samples/PinnedScene/CHECKPOINT.md) tests this through the session callback across process launches. The versioned panel checkpoint belongs to this sample. A future reusable save envelope needs evidence from a second consumer with different state and migration needs before it becomes an engine contract.

The host's update callback can change a snapshot. A general scene-transition lifecycle with asset handoff, a common interaction target registry, action remapping, and audio event delivery each still need their own contract and consumer evidence. No audio device, binding or transition is required to load this checkpoint.

## Which starter to use

- [CleanRoomGame](../../Examples/CleanRoomGame/README.md) pins `8d216048853ccdd297a8070e0a325c8c10375a82`. Its 417-tick scripted route exercises `StreetSimulation` and `Controls`, which encode the street lab's vehicle behavior. The candidate smoke is a separate current-checkout compatibility check.
- [PinnedScene](../../Samples/PinnedScene/README.md) pins `20936ba96da5ccc5ba1ea88fd12b5bd8b42d1194`. Use it to author a consumer-owned interaction, load a checkpoint and compare resumed play against uninterrupted play. Its scene file uses `version: 1` with a camera, resource slots and placements. Changing a camera or placement leaves the checkpoint in the panel's local coordinate system.

## Independent authoring and migration checkpoint

An independent author copied PinnedScene into an external directory, moved the marker from +2 to −2, reversed the 40-step approach, and updated the expected outcomes. The release build against the same remote pin passed the headless smoke. A new process restored an offset of −1.9999992, accepted the action, and changed the snapshot.

The changed route also exposed a compatibility boundary. In the altered copy, an original v1 save at +2 with `completed: false` loaded and stayed incomplete after an action. An original v1 save at +2 with `completed: true` failed validation. The next acceptance step is to preserve both original fixtures and test an explicit consumer-owned migration that restores the corresponding approach and completion on the changed route. Keep the full route and physical play gate (#16), packaging (#28), and license/provenance verification (#33) with their respective workstreams.
