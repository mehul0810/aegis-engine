# ADR 0033: graph-owned scene target generations

**Status:** accepted as an experimental AegisMetal resource path. Host Metal allocation, command-completion retention, custom pass settings, and matched offscreen image output have passed on an Apple M1 Max. Visible presentation and live resize behavior remain open.

Aggregate target-heap accounting is extended by [ADR 0039](0039-shared-render-target-residency-budget.md).

## Context

ADR 0030 established bounded tracked-heap texture allocation for the directional shadow map, while ADR 0032 left generic scene color and depth attachments caller-owned. The generic renderer needs a safe way to own output attachments across resize and command execution without putting Metal ownership into Core or introducing a general graph executor prematurely.

## Decision

Add `SceneSnapshotRenderTargetSet` as one immutable scene output generation. It plans color and depth textures through `RenderGraphPlan`, uses the device's tracked heap sizing and alignment, and checks a per-generation allocation budget before allocation. The default budget is 128 MiB; callers may choose a budget up to the renderer's 1 GiB hard limit. Width and height are individually bounded by the existing 16,384 texture limit, and supported color formats are sRGB BGRA, sRGB RGBA, and linear RGBA16Float with depth32Float.

The color attachment is render-target-only. Pass encoding and ordering remain explicit. `makeRenderPassDescriptor` provides a default clear/store setup, while the renderer overload accepting a caller-prepared descriptor validates that it binds the exact color and depth textures in the generation, then forwards that same descriptor to Metal. This preserves caller load, store, clear, and related pass settings.

An unchanged resize request returns the same generation. A changed extent allocates a new generation; callers may release the old one immediately because each successful encode retains the target set and its heap until command completion. The caller remains responsible for aggregate residency when multiple generations overlap. No texture pooling, aliasing, or cross-generation budget manager is introduced.

## Alternatives

- **Keep all output textures caller-owned:** rejected for this path because allocation budgets and command lifetime would remain split across the renderer and every consumer.
- **Mutate or resize textures in place:** rejected because in-flight commands may still reference the old extent.
- **Add a general render-graph scheduler and transient allocator now:** deferred. The current plan validates and allocates resources but does not encode passes or infer read/write dependencies; this target set proves one bounded resource lifecycle first.

## Consequences

- The generic scene renderer has a graph-allocated color/depth target option with explicit resize-generation and in-flight retention behavior.
- The native `--snapshot-lab` route renders to one generation and blits its color output to the drawable. It defers allocation of a resized generation until prior submissions finish and reports extent-to-ready and allocation duration, limiting this host's resize overlap to two generations.
- Each target set is bounded, but aggregate residency across concurrently live generations is caller-managed. Device metadata and unrelated renderer/pipeline resources are outside this target-set budget.
- New-generation allocation may hitch and temporarily increase resident memory during resize; neither effect has been measured in a visible application.
- Exact offscreen output can be compared against direct caller-owned targets. Timing comparisons do not imply a gain; serial GPU tails remain highly variable.
- The fixed street renderer remains unchanged and pass encoders remain manual.

## Validation

`SceneSnapshotRendererTests` verifies allocation budgets, dimension and format handling, same-extent identity, new-extent creation, exact target-generation compatibility, caller-selected clear color via GPU readback, and retention until command completion. On 2026-11-30, the focused regression passed on the host Apple M1 Max. `swift build --disable-sandbox` compiles the native generic-scene host and `aegis-demo --snapshot-lab` route; a locked desktop prevented visual and interactive resize inspection in the current session.

`aegis-benchmark --scene-snapshot-graph-check` compares direct caller-owned targets with graph-owned target sets at 1280×720 using two views, 10 warmups and 120 measured samples per path and tier. Three release invocations on an Apple M1 Max passed exact output byte equality and per-view submission checks at 64, 256 and 1,024 input instances. Both paths reported 15,990,784 allocated bytes across their two color/depth pairs; graph logical bytes were 14,745,600 and each target-set budget was 33,554,432 bytes. GPU p50 ranges were close across the paths, while p95 reached 1.81–3.82 ms and varied substantially. No performance advantage is established; see [PERFORMANCE.md](../../PERFORMANCE.md).

## Reconsider when

Visually inspect the native generic-scene sample, resize its drawable while commands are in flight, and record allocation hitches plus peak overlapping target residency. Establish aggregate residency policy before adding automatic resize handling, pooling, aliasing, or general graph pass execution.
