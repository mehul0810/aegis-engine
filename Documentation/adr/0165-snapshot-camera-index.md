# ADR 0165: Reuse conservative camera bounds across snapshot views

## Context

[ADR 0109](0109-bounded-cpu-scene-visibility-reference.md) tested an isolated
CPU hierarchy. Rebuilding it per camera would spend more time than the existing
sphere scan on the measured static workload. A caller also needs to know when
an old hierarchy could hide a newly visible object.

## Decision

A renderer can prepare one immutable [camera index](../../Sources/Render/SceneSnapshotCameraIndex.swift)
outside its frame loop for up to 65,536 instances, within its own instance limit.
The builder validates every layer, interpolates the pose, and uses the largest
registered radius across a logical mesh's detail levels scaled by the largest
absolute scale component. An unresolved mesh or unusable local position makes
the index unavailable. Ordinary scan validation still applies to visible layers.

A direct or scheduled pass can supply the index using the new overload. It
uses the selected camera's current frustum. The renderer token, full instance
array, interpolation fraction, local origin and coordinate allowance must match.
A mismatch selects the normal scan, including its error checks. Layer masks,
final LOD choice, light culling and draw ordering stay with the submission plan.
The original overloads and default settings are unchanged. A caller can inspect
`usedCameraIndex` in the returned statistics.

## Consequences

The index retains a copy-on-write reference to the input, hierarchy storage and
a renderer identity token. It retains no renderer or GPU resources. The caller
bounds the number of retained indices. Logical bytes exclude spare capacity,
temporary build storage and allocator metadata. Comparing equal arrays with
different storage can cost a full pass. This favors repeated views of the same
static set. It does not accelerate a changing active set, perform occlusion,
select shadow casters or traverse the hierarchy on the GPU.

Use the [matched comparison](../development/interaction-lab.md) and stale-index
readbacks before changing the default. Revisit GPU traversal or a dynamic
index only after measuring update frequency and submitted work in a game.
