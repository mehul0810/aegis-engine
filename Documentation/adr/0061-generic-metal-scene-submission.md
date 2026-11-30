# ADR 0061: experimental generic Metal scene submission

**Status:** accepted as an experimental AegisMetal path. Local offscreen Metal image and timing checks pass on an Apple M1 Max; visible presentation and production workload evidence remain open.

## Context

Core's `RenderSceneSnapshot` is renderer-neutral, while `StreetRenderer` is deliberately tied to the fixed street lab scene. Extending the lab renderer with game-owned mesh lookup would couple reusable scene submission to fixture-specific camera, geometry, and pass state. The engine needs a small Metal consumer that proves the Core contract reaches indexed draws while preserving game-owned mesh identity and content boundaries.

## Decision

Add `SceneSnapshotRenderer` in AegisMetal. The consuming game passes an immutable table of `SceneRenderMesh` values at renderer construction; each entry associates a nonzero game-owned mesh ID with a validated Core `SceneMesh`. The renderer loads no paths and executes no content. A visible instance with an unresolved mesh ID fails before command encoding. The table cannot change during the renderer's lifetime; asset generations, hot reload, streaming, and unload remain future work.

One encode call selects one view and a caller-supplied layer mask. Effective visibility is the intersection of the view mask, instance mask, and caller mask. The selected camera and instance poses use the snapshot interpolation alpha and each view's local world origin. Camera orientation is camera-to-world, with local −Z forward and +Y up. Local Float conversion and transform headroom are validated before resource writes.

Visible instances are sorted by mesh ID and instance ID. Each mesh group uses one transform range, and each of that mesh's opaque submeshes uses an indexed instanced draw with the group's `baseInstance`. Existing Street material shaders handle legacy color, scalar metallic-roughness, base-color maps, and mapped metallic-roughness/normal materials. Negative-scale parity is carried in the transform record so tangent-space normal mapping keeps its handedness. The view may carry one optional directional key light; omitted keys retain the shader’s previous fixed source. This path has only the existing ambient/fog reference and no dynamic light list, shadows, reflections, transparency, GPU visibility, or LOD. The light contract is recorded in [ADR 0065](0065-per-view-directional-light-for-scene-snapshots.md).

`SceneSnapshotRendererBudget` bounds mesh count, snapshot instance count, texture-object count, direct draw-call count, and logical resident resource bytes before Metal allocations. The standard budget is 128 meshes, 65,536 instances, 2,048 textures, 4,096 draws, and 256 MiB. Hard ceilings are 1,024 meshes, 262,144 instances, 16,384 textures, 16,384 draws, and 1 GiB. Logical bytes include vertex/index/tangent buffers, mip texels, fallback texels, and three in-flight transform buffers; driver metadata and pipeline-state allocations are excluded.

The renderer owns three transform buffers. A lock-protected free-slot pool returns the exact buffer index from the command buffer's completion callback, including when completion order differs from encode order. `encode` calls are single-render-thread owned. Commands must use the renderer's queue, have retained resource references, and be committed after encoding. Render targets must be compatible with the renderer's pixel/depth formats and use the same Metal device.

## Alternatives

- **Extend `StreetRenderer`:** rejected because its input and pass sequence are a fixed lab simulation and would make generic mesh/view support depend on street fixture state.
- **Put GPU ownership in Core:** rejected because Core must remain usable by headless games, tools, and simulations without importing Metal.
- **Draw each instance separately:** rejected because it would turn a bounded large snapshot into one CPU draw call per object. The initial path sorts on CPU and batches by mesh instead.

## Consequences

- A game can submit multiple mesh instances across multiple views without making Core depend on Metal or giving the renderer ownership of game rules.
- CPU work is bounded by the configured snapshot limit but includes a full visible-instance scan and sort per encoded view. The GPU receives one indexed draw per visible mesh group and submesh; no GPU cost or frame-time improvement is claimed.
- Renderer initialization owns the resolved `SceneMesh` GPU resources and uses shared, mipmapped textures. The logical budget does not measure driver overhead or residency pressure elsewhere in the game.
- Outputs may target sRGB SDR or linear RGBA16Float. HDR targets need a later tone-mapping/presentation path and do not establish HDR display support.
- The fixed street renderer and lab content are not migrated to this API.

## Validation

`SceneSnapshotRendererTests` exercises per-view layer filtering, interpolation, mesh grouping, camera orientation, draw-call/instance bounds, unresolved IDs, mirrored-scale tangent handedness, slot reuse after out-of-order completion, and the bright-pixel classifier. Its Metal readback route draws red and green meshes through two views and a two-mesh base-instance group; it also checks rejection of unretained command buffers and, when available, foreign-device targets.

On 2026-11-30, the physical readback test and tracked-heap allocation test passed with host Metal access on an Apple M1 Max. `aegis-benchmark --scene-snapshot-check` rendered two selected views/layers at 1280×720 and passed color-isolation and submission-count checks for 64, 256, and 1,024 synthetic input instances. Five release invocations used 10 warmups and 120 serial measured submissions per tier. The latest three had GPU p50 ranges of 0.070–0.095 ms, 0.066–0.087 ms, and 0.071–0.093 ms by tier. Two earlier invocations of the same timed workload showed GPU p95 up to 3.32 ms; the latest three had p95 below 0.28 ms and p99 up to 0.93 ms. This unexplained run-to-run variation makes the short benchmark unsuitable as a stable performance target. The renderer reported 147,864 logical bytes, and the four color/depth targets reported 15,990,784 allocated bytes in total. See [PERFORMANCE.md](../../PERFORMANCE.md) for methodology and CPU/wall timing ranges. These are small synthetic offscreen checks; the local native window, representative game content, sustained thermals, other devices, and production performance remain unverified.

## Reconsider when

The graph-owned scene target generation and direct-target comparison are now recorded in [ADR 0062](0062-graph-owned-scene-target-generations.md). Next, wire that generation into a visible native sample and measure live resize hitches and overlapping command lifetimes. Revisit the renderer resource table and budgets before adding asset hot reload, generation-aware references, streaming residency, dynamic light lists, transparency, or GPU-driven visibility.
