# ADR 0222: Reconstruct a larger image from jittered scene traces

## Decision

Extend the [serial trace reference](0221-scene-trace.md) behind explicit options.
Keep the default raster path and the original one-bounce trace available.
The [renderer](../../Sources/Render/SceneTraceRenderer.swift) accepts
`reconstructionScale: 2` to double each output dimension. Input dimensions
remain limited to 1024 per axis and 524288 pixels in total. At 960×540 the
texture payload is 168 bytes per input pixel (five half-float color buffers,
four float hit buffers and two double-resolution half-float histories).
This excludes driver padding, geometry, CPU readback and captured frames.

* `secondBounce` continues the cosine-weighted diffuse ray once more.
  Emission and direct lighting contribute at both hits. There is no
  recursive glossy transport.
* `stableReflections` uses four stratified GGX samples. A separate mirror
  ray on smooth surfaces identifies changes of reflected triangle,
  glazing, environment or hit position even when the primary object
  stays visible. This is a proxy for the reflected lobe.
* `glazing` uses the snapshot's single XY pane and centered aperture.
  Primary reflections sample scene geometry with the authored sky
  gradient on misses. Secondary crossings use the gradient. Shadow
  rays attenuate by transmission. There is no solid refraction, sorted
  stack of panes or general transparent mesh pass. Where two smooth
  reflectors overlap the front pane owns the guide. A pane over sky
  gets fresh samples without history.
* [CPU skinning](../../Sources/Render/SceneTraceSkin.swift) uses up to 256
  joints and four influences. Supply the resulting registered mesh IDs
  via `deformedMeshes`. Changes to topology or materials are rejected.
  A pose change rebuilds the BVH and restarts history for the whole
  image. The fixture demonstrates deformation, not skinned motion vectors.

## Consequences

Alternate quarter-pixel input offsets in both axes. The resolve uses
same-primitive spatial taps, reprojects to a fixed output lattice and
gives centered samples more weight. History length counts accepted frames,
not independent native samples. A cut, changed lighting or changed geometry
rejects history. The maximum output area is 2097152 pixels. Larger transport
workloads use at most 16 disjoint row bands of at most 150 billion worst-case
node visits each. Each band completes before the neighborhood filter runs.
This is a work bound, not a latency guarantee.

See the [storefront check](../development/snapshot-weather-evidence.md)
for reproduction. The path is synchronous and uses CPU readback. No default
selection, MetalFX quality verdict, interactive frame budget, general
transparency qualification or production fidelity claim follows.
