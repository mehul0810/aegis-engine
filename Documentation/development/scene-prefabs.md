# Scene composition and seeded placement V1

## Frozen acceptance for #145 and #151

Use `swift test -j 2 --filter ScenePrefabTests` on macOS. Set
`AEGIS_MEASURE_SCENES=1` for the CPU gate. Load a fixed two-node
SceneDocument V1 with a child preceding its parent. Resolve 64 copies
(128 instances) twice with the same seed at 10¹² metres. Require exact
ordered values and matching SHA-256, including after reversing input.
Check rotated/scaled child offsets within 0.001 m, stable IDs, isolated
overrides, invalid references, cycles, refusal, cancellation and recovery.
Changing one placement must rebuild just one copy. Removing all placements
must release all output from the new result. Require 20 full generations
with nearest-rank p95 under 33.34 ms and at most 128 KiB of logical
instance payload per result. Measure CPU generation including hashing,
excluding source decoding. This is a generated CPU fixture. It measures
neither allocator high-water marks nor GPU resources.

## Static prefab contract

The consumer owns the original source, immutable mesh allowlist, parent
links and nonzero copy IDs. Decode the local nodes with the existing
`SceneDocument.decode` and its normal byte, structure and visibility
checks. The document's authoring views must accommodate the uncomposed
poses. Build `ScenePrefabV1(document:parents:meshes:)` using instance
IDs for parent links. Each node is a mesh. There are 1–64 nodes and
1–256 allowed nonzero mesh IDs. No parent means a root. Cycles,
unknown links, undeclared mesh references and invalid IDs fail before
publication. Traversal scans in ascending node ID and emits a node
once its parent has been emitted, repeating at most 64 times.

`instantiate(copy:root:meshOverrides:poseOverrides:)` returns ordinary
static `SceneRenderInstance` values. The nonzero UInt32 copy ID forms
the upper half of the instance and entity IDs. Each lower half retains
the corresponding nonzero source ID, which must fit UInt32. Shared
entity IDs remain shared within a copy. Overrides replace only the
selected local pose or mesh for this copy. A parent rotates and scales
the child translation before adding it to its absolute position in
Double metres. Rotations compose parent first in quaternion product
order and scale multiplies. All transforms require positive uniform
scale to exclude shear. The caller owns local precision and must check
its own destination view limits, resolve meshes, and validate the final
snapshot. No ECS instance, camera or renderer resource is created.

## Seeded recipe and cleanup

`SeededSceneV1` takes up to 256 unique placements of one prefab and
a caller ceiling of 0–4,096 output instances. Each copy starts a
SplitMix64 stream at seed XOR (copy ID shifted left 32 bits). Its first
two words select X and Z offsets by remainder modulo twice the UInt16
centimetre radius plus one, minus the radius. This is bounded aesthetic
variation with a small modulo bias. The game chooses anchors, dimensions,
overrides and any collision or terrain rules.

For per-copy edits, use the throwing placement initializer. For example,
replace source node 2's mesh and change its parent's local transform.

```swift
let edited = try SeededSceneV1.Placement(
    copy: 2, root: anchor, jitterCentimeters: 100,
    meshOverrides: [2: 9], poseOverrides: [1: localParent])
```

Use an empty dictionary for an unchanged channel. The three-argument
initializer still produces an unmodified copy. Each dictionary accepts
at most 64 entries. Generation enforces the template's actual node count,
mesh allowlist, node IDs and transform restrictions through the same
instantiation code as a single copy. Jitter still applies to the anchor.
A parent edit propagates to its descendants. The source template and
other copies retain their original values. Include both dictionaries in
placement equality so adding, editing or removing an override rebuilds
that copy. A changed recipe can still produce the same output digest if
the resulting instances are identical.

Run `AEGIS_MEASURE_SCENES=1 swift test -j 2 --filter ScenePrefabTests`
and `python3 Scripts/test-runtime-probe.py` on a committed revision.
The edited workload uses the same 64 copies and budgets above. Copy 2
gets mesh 9 on its child and a half-turn around Y plus a three-metre
lift on its parent. Its expected output digest is
`544800f7597c37a3b432cfead03337a89979561d37505df16afb72c3971f9cd9`.
The engine-authored external SwiftPM client also submits the edited
instances to a bounded snapshot and restores the original recipe.
Neither fixture establishes independent asset or game qualification.

Record the caller's nonzero source revision alongside the exact source
and seed. To reuse work, pass a prior result. Unchanged placements are
copied only if the prefab, revision and seed all match. Removal omits
a copy. Generation polls cancellation before each placement, before
each output record and before returning. Failures throw without
mutating the old result. Publish only on success, dropping old values
when readers finish. No retained chain, shared cache or background work
is required. A caller cancellation callback must itself be bounded.

The SHA-256 input starts with version 1 as UInt32, source revision and
seed as UInt64. Static instances follow in ascending copy order then
traversal order. Each 76-byte record has four UInt64 values (instance,
entity, mesh, visibility mask), XYZ Double metres, XYZW Float orientation
and one Float scale. All fields use little-endian bits. Digest scratch
is at most 20 + 76 × 4,096 bytes before allocation overhead. This hashes
the output and revision metadata, excluding mesh bytes. Preserve source
provenance separately. The pinned CPU regression expects
`aa495bf20fcf88bc48997f42133ac0b483ff87490514396794956d0d6fb1dca2`
for revision 1 and seed 42. Floating-point parity on other runtimes,
independent consumer validation and production qualification remain open.
