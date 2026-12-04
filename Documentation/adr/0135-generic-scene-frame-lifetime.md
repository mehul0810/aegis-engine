# ADR 0135: Submit-or-abandon lifetime for generic scene frames

## Status

Proposed for issue #52 (2026-12-04). The public source break requires owner approval before merge.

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

## Costs and follow-up

This replaces the public `encode(..., command:)` overloads. The change is source-breaking: preserving
that path would let callers submit the raw command after an abandon, bypassing the lifetime contract.
Callers migrate to `beginFrame()` and `SceneSnapshotFrame`. The scoped frame surface supports
blit, render and compute encoders, event waits, drawable presentation, completion callbacks and
synchronous waiting; it does not expose arbitrary `MTLCommandBuffer` operations. Add any missing
operation as a scoped frame method rather than returning the raw command.

Because this changes a public API, owner approval is required before the proposal is merged. Keep the
pull request in draft until that decision and Metal-backed acceptance evidence are available.

The renderer remains single-render-thread owned; this decision does not add parallel encoding.
Metal tests gate command retirement with a shared event, verify that submitted multi-view slots stay
busy, then verify successful rendering after retirement. Target tests verify that abandoned graph
generations release their charge while the frame token remains alive, and that failed encodes release
new target retention so a later valid encode can proceed. Native visible-window inspection is
separate from this resource-lifetime contract.
