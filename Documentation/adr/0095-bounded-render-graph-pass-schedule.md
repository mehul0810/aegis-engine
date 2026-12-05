# ADR 0095: Define a bounded render-graph pass schedule contract

## Status

Accepted for the bounded generic opaque, depth, and presentation route. GPU parity and visible host qualification remain pending.

## Context

`RenderGraphPlan` already validates bounded resources, derives dependency order and tracks pass
lifetimes. Its read/write sets do not express texture use, attachment load/store behavior, or a
frame execution cursor for a generic pass sequence. The native scene host still encodes opaque,
depth and resolve work manually.

## Decision

Add a bounded `RenderGraphPassSchedule` over `RenderGraphPlan`. Each pass declares sampled texture
inputs, color or depth attachment intent, or a same-format transfer source and destination.
Compilation checks texture usage and format, one color and one depth attachment with matching
extents, transfer extent and format parity, input/output references, duplicate use, stored graph
outputs, discarded resources, and resource-derived plus explicit dependency order. Caller-owned
texture metadata can be marked external independently of initial availability; it is validated but
excluded from graph allocations. Uninitialized external targets can be cleared, while sampling or
loading them before a write is rejected. Store is allowed only after a clear or load of defined
contents. Discarding initial contents leaves untouched pixels undefined, and this contract cannot
prove full draw coverage, so an attachment with a discard load must also discard its result.
Each transfer pass must contain exactly one source and one destination, with matching extent and
format, and cannot mix with render attachments or sampled inputs. A presentation destination must
be renderable, non-memoryless, and report `isFramebufferOnly == false` on the actual texture.
The schedule exposes an execution cursor that accepts only the compiled order and declares a
single-queue policy.

`SceneSnapshotRenderTargetSet` compiles the generic opaque color/depth pass followed by a transfer
resolve to caller-owned presentation output. The target textures are allocated from the schedule's
graph plan. `SceneSnapshotRenderer.encodeScheduled` enters the opaque pass before drawing and
`encodeResolve` validates the output format, extent, storage and usage, then records the scheduled
blit in the same private command buffer. The existing target-set overload that accepts
caller-prepared attachment actions remains unscheduled and preserves that compatibility contract
before scheduled execution starts. Once the opaque pass begins, renderer legacy encoders reject
writes to either scheduled texture for that frame. Custom scoped encoders must not write either
texture between `encodeScheduled` and `encodeResolve`.
Successful scheduled encoding still retains the immutable target generation until Metal completion.
The native snapshot host uses the scheduled calls; its submission, resize, and shutdown ownership
remain unchanged.

Transient aliasing, cross-queue execution, and general pass pooling stay out of scope until device
measurements justify them. GPU output parity, resize/failure injection, in-flight generation behavior
through the new resolve route, and pass/attachment traffic profiling remain follow-up qualification.

## Consequences

The pass schedule remains bounded and can be tested with synthetic fixtures independently of host
lifecycle ownership. Attachment intent is distinct from Metal storage mode; one color target and
one depth target per pass are modeled, and render or transfer extents must match. The generic route
now uses the schedule for opaque, depth, and presentation-copy ordering. The street path remains an
independent comparison fixture.

## Validation

`swift test --disable-sandbox --jobs 2 --filter RenderGraphPassScheduleTests` passed all 19
graph-only tests, including transfer-pair, transfer extent/format, output accounting, pass ordering,
and destination-policy cases. The full `swift test --disable-sandbox --jobs 2` exited successfully.
The new `SceneSnapshotRendererTests/testScheduledGraphRouteEnforcesOrderOwnershipAndRetry` compiled,
but skipped because `MTLCreateSystemDefaultDevice()` returned nil; Metal-dependent rendering checks
also skipped on this host. `swift build -c release --disable-sandbox --jobs 2 --product AegisPlatform`
passed. `python3 -B Scripts/validate-adrs.py`, `python3 -B Scripts/validate-capabilities.py`, and
`git diff --check` passed.

A previous full `swift build -c release --disable-sandbox --jobs 2` attempt failed while generating
`aegis-scene.dSYM`: `dsymutil` returned `Operation not permitted`. GPU readback equality, in-flight
resize and failure injection through the scheduled route, native visual output, and Apple GPU
pass/attachment traffic profiling remain unverified for a coordinated hardware run.
