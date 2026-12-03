# ADR 0095: Define a bounded render-graph pass schedule contract

## Status

Accepted for the first generic scheduling slice. Metal encoding and host integration remain deferred.

## Context

`RenderGraphPlan` already validates bounded resources, derives dependency order and tracks pass
lifetimes. Its read/write sets do not express texture use, attachment load/store behavior, or a
frame execution cursor for a generic pass sequence. The native scene host still encodes opaque,
depth and resolve work manually.

## Decision

Add a data-only `RenderGraphPassSchedule` over `RenderGraphPlan`. Each pass declares sampled texture
inputs and color or depth attachment outputs, including load and store intent. Compilation checks
texture usage and format, one color and one depth attachment with matching extents, input/output
references, duplicate use, stored graph outputs, discarded resources and resource-derived plus
explicit dependency order. Caller-owned texture metadata can be marked external independently of
initial availability; it is validated but excluded from graph allocations. Uninitialized external
targets can be cleared, while sampling or loading them before a write is rejected. Store is
allowed only after a clear or load of defined contents. Discarding initial contents leaves
untouched pixels undefined, and this contract cannot prove full draw coverage, so an attachment
with a discard load must also discard its result.
The schedule exposes an execution cursor that accepts only the compiled order and declares a
single-queue policy.

Keep this contract graph-only for this increment. It does not issue Metal commands, change target
generation lifetime handling, or alter the native host. The generic opaque/depth/resolve route,
GPU readback parity, resize/failure injection, in-flight retention integration, and pass/attachment
traffic profiling remain required follow-up work. Transient aliasing and cross-queue execution stay
out of scope until device measurements justify them.

## Consequences

The pass schedule can be validated with synthetic unit fixtures independently of lifecycle
ownership. Attachment intent here is distinct from Metal storage mode; only one color target, one
depth target and sampled texture inputs are modeled, and attachments must share an extent. Existing
street and generic renderer paths remain comparison fixtures and continue to encode manually.
