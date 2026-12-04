# ADR 0136: Submit-or-abandon lifetime for generic scene frames

## Status

Accepted for issue #52 (2026-12-04). The owner delegated the renderer API choice and selected
renderer-owned frame submission. This records the API decision; merge and release remain separate.

## Context

`SceneSnapshotRenderer` uses one of three transform buffers for each encoded view containing
instances. Those slots were released only by command completion. A caller that discarded an
encoded but unsubmitted command never reached completion, leaving a slot unavailable and
eventually blocking later frames. A single command may also contain several views, each with its
own transform slot.

A frame token around a caller-owned `MTLCommandBuffer` cannot revoke the caller's reference to that
buffer. The caller could submit it after abandoning the token, or submit it directly and then drop
the token. In either case, a slot could be reused while the GPU still reads it. Render-graph target
generations also need to follow the same submit-or-abandon lifetime.

## Decision

`SceneSnapshotRenderer.beginFrame()` creates a private command buffer and returns a
`SceneSnapshotFrame` that owns it. The raw buffer is not exposed. The frame offers scoped blit,
render and compute encoders, event waits, presentation, completion callbacks and synchronous
waiting so callers can add their work without submitting around the frame lifecycle.

Pass the same frame to every view encoded into the command. `submit()` transitions the frame once
and commits its command; its completion handler returns all transform slots and target generations
after Metal retires the command. `abandon()` drops the unsubmitted command, returns its slots and
target generations immediately, and blocks further encoding or submission through that token.
Dropping an unsubmitted token abandons it as teardown. Abandoning a submitted frame is a no-op so
live GPU work keeps its resources.

User completion callbacks can be registered only after submission. Rejecting callbacks on an
unsubmitted frame prevents a closure that captures its frame from creating a cycle that would stop
frame teardown from abandoning the command.

## Caller migration

This replaces the public `encode(..., command:)` overloads. The change is source-breaking by design:
the old caller-owned command buffer could be submitted after its frame was abandoned, or submitted
directly after its token was dropped. Either case bypasses the lifetime state and permits resource
reuse while Metal work remains in flight.

Replace caller-owned command creation, encode and commit with a renderer-owned frame:

```swift
let frame = try renderer.beginFrame()
let statistics = try renderer.encode(snapshot: snapshot,
                                     viewIdentifier: viewIdentifier,
                                     layerMask: layerMask,
                                     pass: pass,
                                     frame: frame)
try frame.submit()
try frame.waitUntilCompleted() // optional when the caller needs synchronous readback
```

Pass the same frame to every view that belongs to one submitted command. Use
`withRenderCommandEncoder`, `withBlitCommandEncoder`, or `withComputeCommandEncoder` for additional
work, and use the frame's event-wait, drawable-presentation, and completion-handler methods when
needed. The scoped surface does not expose arbitrary `MTLCommandBuffer` operations; add any missing
operation as a frame method rather than returning the raw command.

## Costs and follow-up

The renderer remains single-render-thread owned; this decision does not add parallel encoding.
Metal tests gate command retirement with a shared event, verify that submitted multi-view slots stay
busy, then verify successful rendering after retirement. Target tests verify that abandoned graph
generations release their charge while the frame token remains alive, and that failed encodes release
new target retention so a later valid encode can proceed. Native visible-window inspection is
separate from this resource-lifetime contract.
