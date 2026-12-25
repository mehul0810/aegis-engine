# Heterogeneous nested scene prefabs (issue #145)

The existing [static prefab and seeded placement](scene-prefabs.md) APIs are
unchanged. One `ScenePrefabV1` owns a bounded local node forest and can
instantiate any nonzero copy ID. `SeededSceneV1` repeats one such prefab.
The new `ScenePrefabHierarchyV1` composes copies of **different** existing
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

Regression source exercises different templates, rotated/scaled nested
anchors at 10^12 metres, stable IDs, parent edit propagation, independent
reuse, explicit removal/recovery, invalid anchor, cycle, cancellation,
budgets and destination-local limits. No tests/builds have run for this
draft. Independent authored scene/asset integration, ECS/renderer
ownership and teardown evidence, physical memory/time measurement, and
dynamic transform history remain open. This is static composition, not
an engine-wide world-size limit or capability promotion.
