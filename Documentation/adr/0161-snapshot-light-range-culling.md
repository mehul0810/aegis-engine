# ADR 0161: Cull local light ranges against the selected camera

## Context

[Snapshot lighting](0157-snapshot-environment.md) evaluates each submitted light
for every covered fragment. A neighborhood can have many valid emitters whose
range cannot reach any visible fragment. A spotlight center outside the view can
still illuminate visible geometry.

## Decision

Use the existing opt-in camera frustum for conservative range tests. The
[submission plan](../../Sources/Render/SceneSnapshotSubmissionPlan.swift) uses
the same interpolated camera matrix for instances and light volumes. Each
point or spot contribution lies inside its range sphere. Keep every intersecting
sphere in stable ID order and report how many emitters reached the shader.
Core still admits at most 32 lights per view before culling. Invalid emitter
ranges and cone widths still fail before packing. A camera movement cannot
turn a malformed light into an accepted one.

Scale the clip-plane rounding margin by the absolute projection terms before
cancellation. Both sphere and box tests keep uncertain intersections. This
can increase false positives at large view-relative offsets. Games should
keep working coordinates near the camera.

## Evidence and limits

[Readback tests](../../Tests/Rendering/SceneEnvironmentTests.swift) cover a
light outside the view whose range reaches the center, two cameras, a shifted
origin and an intermediate camera pose. [Frustum tests](../../Tests/Rendering/SceneSnapshotRendererTests.swift)
check large cancelling coordinates. The [benchmark](../../Benchmarks/GPU/SceneEnvironmentReference.swift)
compares the same snapshot with and without culling, checks identical pixels and
alternates the order of timed pairs. The benefit depends on coverage and light
distribution. Lights inside the frustum still incur per-fragment work.
