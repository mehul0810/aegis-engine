# Heterogeneous nested scene prefabs (issue #145)

The existing [static prefab and seeded placement](scene-prefabs.md) APIs are
unchanged. One `ScenePrefabV1` owns a bounded local node forest and can
instantiate any nonzero copy ID. `SeededSceneV1` repeats one such prefab.
[`ScenePrefabHierarchyV1`](../../Sources/Core/ScenePrefabHierarchy.swift)
composes copies of **different** existing
prefabs, allowing a whole fixture to be attached to a particular node of
another copy. It remains a renderer-neutral static authoring option, not
an ECS replacement or procedural game policy.

A consumer supplies a nonzero source revision, up to 64 validated
templates with distinct nonzero stable IDs/revisions, and up to 256
placements with distinct nonzero UInt32 copy IDs. Each placement selects a
template and either:

- has a world-space root, or
- references a parent copy and its nonzero UInt32 local node ID. In this
  case the root is interpreted in that node's local frame.

For example, attaching one whole fixture below an existing anchor:

```swift
let lamp = try ScenePrefabHierarchyV1.Placement(
    copy: 7, templateID: lampTemplateID, root: offset,
    attachment: .init(parentCopy: 3, parentNode: 12),
    meshOverrides: [1: lampMeshID])
```

The consumer chooses anchor and transform meanings; no implicit
attachment is inferred. For positive uniform scales, compose translations
in Double metres, rotate and scale the offset by the parent, and multiply
orientations and scales in parent-first order. Then delegate each resolved
anchor and local override table to the existing prefab instantiation.
The original stable IDs retain copy in the upper 32 bits, local node or
entity in the lower 32 bits. This prevents collisions across distinct
copies, while preserving deliberately shared entity IDs within a copy.

Validate the aggregate instance ceiling (up to 4096) before allocating
output; bound hierarchy depth to a caller-selected 1...64. Validate
template and parent references, reject cycles and unknown anchor nodes,
and enforce the existing prefab's mesh/pose override rules. Resolve
copies in deterministic parent-before-child order by scanning ascending
copy IDs; a maximum of 256 passes over 256 placements bounds graph work.
Publish only the returned immutable result. A failure or cancellation
retains the previous result.

Passing a prior generation permits reuse only when source revision,
template ID/revision/value, placement and resolved world root all match.
Changing a parent anchor propagates through descendants; unchanged
independent copies may be reused. Removing a placement omits its copy;
explicitly omit or reparent dependents (dangling references reject rather
than silently disappear). `removedCopies` lists copy IDs absent in the
new generation; dropping its predecessor after consumer readers finish
releases the previous value. GPU/ECS resource teardown remains
consumer-owned.

The result reports rebuilt copies, logical instance bytes, output digest,
and ordinary static `SceneRenderInstance` values. The SHA-256 stream
contains schema UInt32, source revision UInt64, and fixed-width static
instance records in canonical traversal order (as in the seeded recipe,
excluding source asset bytes). Exact source and mesh hashes remain
consumer-owned. `makeSnapshot` delegates destination budget validation to
`RenderSceneSnapshot`, additionally checks visible instance local
positions, and returns nil if a view's local frame cannot represent
the complete scene. Mesh resolution remains the consumer's job.

## Check the static hierarchy

The [assembly command](scene-document.md#attach-one-prefab-to-another)
connects this API to the V1 destination validator, mesh catalog and Metal
preview. Run these checks on a Mac using the same revision for all products.

```sh
AEGIS_MEASURE_SCENES=1 swift test -j 2 --filter 'ScenePrefab'
swift build -j 2 -c release --product aegis-scene
python3 Scripts/test-scene-authoring-cli.py "$(swift build -c release --show-bin-path)/aegis-scene" --measure --with-metal
```

- The [CPU check](../../Tests/Unit/ScenePrefabHierarchyTests.swift)
  uses 32 root copies and 32 dependent copies from two
  templates at 10¹² metres. Each has two nodes sharing one entity. It
  requires the fixed output digest, 128 distinct instance IDs, 64 distinct
  entities, and exact recovery after dropping and reversing the placements.
  Require nearest-rank p95 below 33.34 ms across 20 full generations,
  including the digest, and at most 128 KiB of logical instances.
- The CLI checks the [composition arguments](../../Tools/SceneDocumentCLI/CompositionArguments.swift)
  with the existing 64-copy seeded case and a smaller authored
  two-template assembly. For each, require the measured invocation to finish
  within two seconds and the cumulative child RSS high-water mark to remain
  within 128 MiB before preview. Both the parent edit and a separate child-only edit
  must change at least
  16 full-pixel equivalents of normalized RGB error at 336×189. Rebuilding from reordered
  inputs after invalid assemblies must reproduce all decoded pixels.
- The [public renderer test](../../Tests/Rendering/ScenePrefabResidencyTests.swift)
  holds two commands behind a Metal shared event.
  Reject a broken attachment without changing the first charge. Both mesh
  generations and target heaps must stay charged until their readers finish.
  Release the old command first and check the new command remains blocked
  and charged. Compare each frame to its own serial reference. Include the
  two 128×72 BGRA readback buffers in staging. Cap the shared estimates
  at 64 MiB and 24 leases. After completion and
  releasing the submitted frames, require zero reservations, logical and
  estimated bytes and leases within 500 ms.

These are engine-owned fixtures. They leave independent authored assets,
game integration, interactive presentation, dynamic transform history and
production qualification open. Logical bytes and estimates exclude allocator
and driver overhead. No world-size limit is inferred.
