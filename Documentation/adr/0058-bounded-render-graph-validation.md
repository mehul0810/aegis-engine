# ADR 0058: bounded render graph validation

**Status:** accepted as an experimental pass-planning seam for the native street renderer. It does not complete REN-004 or replace the renderer's manual Metal resource and encoder construction.

## Context

`StreetRenderer` manually sequences an optional directional shadow pass, the camera scene pass, and an optional motion diagnostic pass. A general graph must describe dependencies and resource lifetimes before it can safely create or alias GPU resources. The first increment needs deterministic checks without changing the existing image path or adding per-frame graph compilation.

## Decision

`RenderGraphPlan` compiles bounded pass and resource descriptors into a stable topological order and inclusive first/last-use indices. It rejects duplicate identifiers, missing references, cycles, reads without an initialized value, multiple writers, unused resources, oversized reference sets, and checked byte totals above the declared budget. The compiler accepts at most 64 passes, 128 resources, 64-byte identifiers, and the caller's byte budget.

`StreetRenderer` builds its supported pass plans once during initialization. Before encoding each pass, it checks that the manual encoder path enters the expected pass in order and completes the selected plan. The existing shadow, scene and motion command encoders retain their draw setup and order. Graph compilation does not occur per frame.

This graph version supports one writer per resource in a frame and uses a conservative sum of declared graph-owned bytes. External targets have no graph-owned allocation size. It does not model dimensions, pixel formats, sample counts, Metal usage flags, resource queues, transient aliasing, GPU barriers, or resource creation and destruction. The standalone `FixedStepClock` API and existing renderer resource paths remain independent of this graph API.

## Validation

`RenderGraphPlanTests` covers stable resource-derived ordering, inclusive lifetimes, execution-order checks, cycles, read-before-write, missing and duplicate use, single-writer enforcement, unused resources, allocation overflow/budget, collection and identifier bounds, and the four street pass variants. The complete `swift test` suite passed 72 tests, including existing renderer readbacks. On an Apple M1 Max, `.build/release/aegis-demo --window-smoke --shadow-lab` requested 60 FPS on a screen reporting 120 FPS maximum and presented three Metal drawables before clean exit.

One pre-change and one post-change release run of `.build/release/aegis-benchmark 1280 720 120` used the same 1280×720 direct-SDR legacy-camera route. GPU p50/p95/p99/max was 0.18/0.56/0.78/5.09 ms before and 0.12/0.14/0.41/0.53 ms after; CPU submission plus GPU wait was 0.45/0.89/1.42/5.62 ms before and 0.38/0.50/0.68/0.85 ms after. The 120-frame readback and route checks passed in both runs. These single samples have substantial tail variation and do not establish a performance improvement or rule out small overhead.

## Follow-up

Add bounded texture dimensions, formats, sample counts, device capability checks, and resource creation only when the graph can validate actual Metal descriptors before allocation. Then prove output equivalence and compare matched CPU/GPU cost before moving pass construction under graph control. Do not add transient aliasing until overlapping lifetimes, queue ordering, failure cleanup and memory-pressure behavior have deterministic coverage.
