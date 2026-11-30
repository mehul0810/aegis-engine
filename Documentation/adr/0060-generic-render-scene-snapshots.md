# ADR 0060: renderer-neutral scene snapshots

**Status:** accepted as an experimental Core contract. It is not a stable game SDK. An experimental Metal consumer is recorded in [ADR 0061](0061-generic-metal-scene-submission.md).

## Context

The street renderer receives a fixed `SceneSnapshot` and derives its buildings, vehicle, player and camera inputs directly. A separate game needs a renderer-neutral way to describe multiple camera views and generic scene instances without pulling Metal or game rules into Core.

## Decision

Add immutable value types in `AegisCore` for per-frame `RenderSceneSnapshot`, `SceneRenderView`, `SceneRenderInstance`, camera and instance poses, perspective parameters, and game-owned opaque identifiers. Core imports no Metal module and owns no mesh, material, texture, command buffer or other renderer resource. The consuming game resolves mesh identifiers using its own asset registry. Instance identifiers are unique within one snapshot; entity identifiers may repeat for multiple mesh instances.

Each view supplies its camera history, projection, visibility mask, nearby `WorldPosition` origin and maximum per-axis Float conversion distance. Instances carry previous/current transforms and their own visibility mask. Snapshot construction validates the selected interpolation sample, duplicate view/instance IDs, hard count limits and the game-selected logical element-byte budget before allocating identifier-validation sets. Positions stay in double-precision world metres until converted relative to a particular view. This API imposes no global map extent or world-coordinate maximum.

Orientations are normalized x/y/z/w quaternions and interpolate along the shortest arc. Scale components are finite, nonzero and bounded to absolute magnitudes from 0.000001 through 1,000,000; a sampled transform that becomes singular is rejected. A snapshot may contain at most 16 views, 262,144 render instances and 256 MiB of logical view/instance element payload. A game selects lower limits for each snapshot. The byte count excludes Swift array capacity, temporary identifier-validation sets, referenced assets, and renderer/GPU memory.

## Consequences

- Games can prepare render state for separate cameras and view-layer selections without placing game rules or content in engine interfaces.
- A game can stream large absolute worlds and choose a different nearby origin and local conversion budget for each view.
- The Metal consumer, game-owned asset registry, generation-aware handles, shader implementation, material overrides and resource residency live outside Core. Core carries the optional view-scoped directional key value without importing Metal.
- Snapshot construction performs bounded linear validation and temporary identifier tracking. No CPU frame-time or allocation improvement is claimed; measure this path on representative workloads before making it the default submission format.
- The fixed street simulation and renderer remain useful lab paths; they have not been migrated to this API.

## Validation

`RenderSceneSnapshotTests` checks normalized/invalid orientation input, shortest-arc interpolation, double-precision positions at large coordinates, singular scale rejection, projection/view bounds, per-view origin conversion, multiple views and masks, duplicate IDs, count/byte budgets, and far-away entities whose local conversion is outside the selected view budget.

## Follow-up

The initial consumer is specified in [ADR 0061](0061-generic-metal-scene-submission.md). Compare its two-view/two-layer image route with a fixed reference and measure CPU submission, GPU time and resource use on physical Apple Silicon. Define asset-handle generations and streaming/residency ownership before claiming broader scene integration. Keep the current StreetPack bounds local to that fixture.
