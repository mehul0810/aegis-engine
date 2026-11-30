# Skinned mesh authoring pack

`SkinnedMeshPack.read(from:limits:)` loads one local, data-only rig, mesh
and clip. `decode(_:limits:)` accepts the same UTF-8 JSON bytes. The
[original bundled fixture](../../Sources/Assets/Scenes/rig-lab-v1.json)
runs through the rig lab and the native SDR and HDR-resolved validation.

| Field | Version 1 value |
| --- | --- |
| `version` | `1` |
| `skeletonID` | Game-assigned unsigned 64-bit layout and bind-pose ID |
| `mesh` | Base64 of a [validated static mesh pack](static-mesh.md), JSON V1–V5 or binary V1 |
| `joints` | Ordered objects with unique unsigned 32-bit `id`, optional earlier `parent` index, and `rest` transform row |
| `influences` | One object per mesh vertex, each with four `joints` indices and four `weights` |
| `clip` | `duration` in seconds and `tracks`. Each track has a unique `joint` index and `keys` of `time` and `local` transform rows. |

A transform row holds translation XYZ in metres, rotation XYZW as a unit
quaternion, and positive scale XYZ. Joint indices refer to order in the
joint table. Key times increase strictly within each track and lie between
zero and the clip duration. Untracked joints keep their rest transforms.
The format derives inverse binds from the global rest pose, so mesh
vertices must be expressed in that bind space.

The normal lab profile caps the file at 2 MiB, the joint table at 256,
the clip at 4,096 keyframes, and JSON structural tokens at 100,000. The
caller can set its own `Limits`. Both JSON layers have a depth limit of
16, the nested static pack keeps its existing byte and mesh limits, and
joint indices have an unsigned 16-bit representation. The loader rejects
a final symlink or non-regular file. There are no external resource
references, decompression, script hooks, or network reads.

Use the returned `binding.mesh` in a `SceneMeshResourceTable`. Pass the
binding through `StreetMeshSkin` and sample `asset.clip` for the initial
and later frames of a `NativeStreetScene.SkinnedFrame`. The game owns clip
time and reset. The rig lab demonstrates the public API.

    swift run -c release aegis-demo --rig-clip-check

This is an engine-specific authoring format. Direct glTF skin and animation
import, Blender integration, clip libraries and production asset profiling
remain open.
