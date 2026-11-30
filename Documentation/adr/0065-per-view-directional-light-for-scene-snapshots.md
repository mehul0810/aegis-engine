# ADR 0065: per-view directional lighting for scene snapshots

**Status:** accepted as an experimental Core and Metal reference path. CPU validation passes; host Metal image validation was unavailable in this run.

## Context

`SceneSnapshotRenderer` submits generic game-owned meshes through the existing direct-light material shaders, but those shaders always use one hard-coded directional source. A consuming game cannot select a different key light for a view, which prevents the renderer-neutral scene contract from carrying even basic authored lighting state.

## Decision

Add an optional `SceneRenderDirectionalLight` to `SceneRenderView`. Core validates and normalizes the direction toward the source, bounds linear RGB to 0...1, and bounds relative intensity to 0...64. The intensity is a renderer multiplier, not a calibrated photometric unit. No light list or allocation is added to a snapshot; each view carries at most one directional key.

The generic Metal camera uniform carries the optional light to the existing direct-light shader paths. A configured key replaces the shader's fixed directional source for that view. A view that omits the light retains the previous fallback output. The Street lab's point-light fields and region behavior are unchanged.

This key is unshadowed. Ambient response remains the existing placeholder, and the path does not add calibrated exposure, indirect illumination, reflections, local light lists, cascades, or clustered/deferred lighting. It is an incremental directional-light contract, not a production lighting milestone.

## Alternatives

- **Keep the hard-coded source:** rejected because games cannot author even a per-view key direction or color through the generic scene path.
- **Add a dynamic light list or clustered pass:** deferred until spatial selection, snapshot budgeting, shadow ownership, and measured GPU headroom are designed together.
- **Put lighting in the Street lab API:** rejected because generic game views should not depend on Street fixture bounds or lab simulation types.

## Consequences

- Games can choose a normalized directional key independently for each camera view while preserving large-world floating-origin behavior.
- The view adds two fixed `float4` shader fields; there is no per-light buffer allocation or data-dependent light loop. The configured shader branch and changed direct radiance still require hardware measurement.
- The API remains experimental. Linear color is bounded display-like RGB, and intensity is relative rather than physically calibrated; content cannot claim lux-accurate lighting.
- A configured key does not cast shadows or illuminate indirect surfaces. The separate Street lab point light remains local, region-bounded, and unshadowed.

## Validation

`RenderSceneSnapshotTests` checks direction normalization, invalid values, view scoping, and snapshot byte accounting. `SceneSnapshotRendererTests` checks uniform packing and has a Metal readback that compares distinct red and blue per-view keys; it was skipped here because `MTLCreateSystemDefaultDevice()` returned no Metal device. `SnapshotLabScene` now supplies a warm key through the native generic-renderer sample, but the window could not be visually inspected in this session. The benchmark fixture now uses red and green per-view keys at 64, 256, and 1,024 instances, but its local invocation also stopped before rendering because no Metal device was available. Offline MSL compilation was unavailable because this host has no Metal Toolchain.

## Follow-up

Inspect the visible generic sample and resize it on the native display. Then measure this view-scoped key on Apple Silicon with the repeatable snapshot workload, add representative authored materials and light/shadow references, and decide whether a bounded local-light selection stage is worthwhile. Keep all production and 4K claims separate from synthetic checks.
