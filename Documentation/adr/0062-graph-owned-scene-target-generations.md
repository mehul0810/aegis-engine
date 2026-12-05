# ADR 0062: graph-owned scene target generations

**Status:** accepted as an experimental AegisMetal resource path. Earlier Apple M1 Max evidence covers host Metal allocation, command-completion retention, caller-selected clear color, and matched offscreen image output. The scheduled resolve path still needs GPU parity and visible host qualification.

Aggregate target-heap accounting is extended by [ADR 0068](0068-shared-render-target-residency-budget.md).

## Context

ADR 0030 established bounded tracked-heap texture allocation for the directional shadow map, while ADR 0032 left generic scene color and depth attachments caller-owned. The generic renderer needs a safe way to own output attachments across resize and command execution without putting Metal ownership into Core or adding a transient allocator.

## Decision

Add `SceneSnapshotRenderTargetSet` as one immutable scene output generation. It plans color and depth textures through the `RenderGraphPassSchedule`'s `RenderGraphPlan`, uses the device's tracked heap sizing and alignment, and checks a per-generation allocation budget before allocation. The schedule also describes a caller-owned presentation output and orders a same-format transfer resolve after the opaque pass. The external output is validated but excluded from the graph allocation budget. The default budget is 128 MiB; callers may choose a budget up to the renderer's 1 GiB hard limit. Width and height are individually bounded by the existing 16,384 texture limit, and supported color formats are sRGB BGRA, sRGB RGBA, and linear RGBA16Float with depth32Float.

The color attachment is render-target-only. `makeRenderPassDescriptor` provides the scheduled clear/store setup; `encodeScheduled` validates those actions and enters the scheduled opaque pass. The existing `encode(..., renderTargets:pass:frame:)` overload continues to accept caller-selected load/store actions on the exact target textures, including repeated uses in one frame when scheduled execution has not started. The clear color remains caller-selectable. After the scheduled opaque pass begins, renderer legacy encoders reject writes to its targets for that frame; custom scoped encoders must not write either target between the opaque and resolve passes. `encodeResolve` validates a copy-capable caller-owned output and records the resolve blit in the same frame command buffer.

An unchanged resize request returns the same generation. A changed extent allocates a new generation; callers may release the old one immediately because each successful encode retains the target set and its heap until command completion. The caller remains responsible for aggregate residency when multiple generations overlap. No texture pooling, aliasing, or cross-generation budget manager is introduced.

## Alternatives

- **Keep all output textures caller-owned:** rejected for this path because allocation budgets and command lifetime would remain split across the renderer and every consumer.
- **Mutate or resize textures in place:** rejected because in-flight commands may still reference the old extent.
- **Add transient aliasing, pooling, or cross-queue execution now:** deferred until device measurements justify their complexity and synchronization costs. The bounded opaque/depth/resolve schedule does not alias resources or introduce another queue.

## Consequences

- The generic scene renderer has a graph-allocated color/depth target option with explicit resize-generation and in-flight retention behavior.
- The native `--snapshot-lab` route renders to one generation and executes its scheduled blit resolve to the drawable. It defers allocation of a resized generation until prior submissions finish and reports extent-to-ready and allocation duration, limiting this host's resize overlap to two generations.
- Each target set is bounded, but aggregate residency across concurrently live generations is caller-managed. Device metadata and unrelated renderer/pipeline resources are outside this target-set budget.
- New-generation allocation may hitch and temporarily increase resident memory during resize; neither effect has been measured in a visible application.
- Exact offscreen output can be compared against direct caller-owned targets. Timing comparisons do not imply a gain; serial GPU tails remain highly variable.
- The fixed street renderer remains unchanged and pass encoders remain manual.

## Validation

`SceneSnapshotRendererTests` verifies allocation budgets, dimension and format handling, same-extent identity, new-extent creation, exact target-generation compatibility, caller-selected clear color via GPU readback, and retention until command completion. On 2026-11-30, the focused regression passed on the host Apple M1 Max. `swift build --disable-sandbox` compiled the native generic-scene host and `aegis-demo --snapshot-lab` route; a locked desktop prevented visual and interactive resize inspection in that session. The scheduled resolve implementation adds graph-only transfer validation and routes native presentation through one same-queue command buffer. Its GPU byte parity, in-flight resize and failure cases, visible output, and pass/attachment traffic are pending coordinated Apple GPU qualification.

`aegis-benchmark --scene-snapshot-graph-check` compares direct caller-owned targets with graph-owned target sets at 1280×720 using two views, 10 warmups and 120 measured samples per path and tier. Three release invocations on an Apple M1 Max passed exact output byte equality and per-view submission checks at 64, 256 and 1,024 input instances. Both paths reported 15,990,784 allocated bytes across their two color/depth pairs; graph logical bytes were 14,745,600 and each target-set budget was 33,554,432 bytes. GPU p50 ranges were close across the paths, while p95 reached 1.81–3.82 ms and varied substantially. No performance advantage is established; see [PERFORMANCE.md](../../PERFORMANCE.md).

## Reconsider when

Visually inspect the native generic-scene sample, compare graph-resolved GPU readback with the previous copy route, resize its drawable while commands are in flight, and record allocation hitches plus peak overlapping target residency. Profile pass and attachment traffic on Apple GPUs before considering pooling, aliasing, or additional queues.
