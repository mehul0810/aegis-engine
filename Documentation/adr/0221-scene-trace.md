# ADR 0221: Trace opaque scene triangles as an opt-in lighting reference

## Decision

Keep the raster renderer and its panel approximation available. Use a separate
synchronous [Metal reference](../../Sources/Render/SceneTraceRenderer.swift)
to test light transport through submitted geometry. A camera image alone
cannot show a source behind the viewer. A CPU-built median BVH retains
layer-visible triangles outside the frustum and supports shadow, diffuse
and glossy queries without hardware ray tracing. Changing a rigid pose
rebuilds the tree. Primary rays honor the projection clip planes. Secondary
rays cover the scene bounds.

The caller owns one serial renderer per fixed registry and extent. Recreate
it for resize or mesh replacement. Pass consecutive snapshot IDs, increment
the epoch on cuts and vary the sample seed (period 4096). The result carries
linear half-float RGB and history length in alpha. A failed call invalidates
history. A camera move reprojects primary hits with jitter in pixels, verifies
primitive identity and separation and clips history to a local color range.
Changes in lighting, geometry, origin or projection restart accumulation.
The 32-sample cap becomes an exponential average after saturation.

## Consequences

Each dimension is at most 1024, with at most 524288 pixels, 64 registered
meshes (48 MiB logical), 64 instances, 16384 triangles, 128 material slots
and 32 MiB of sampled texture data. Keep geometry and eye within 65536 m of
the local origin and rebase near fine contacts for precision. Empty or
degenerate geometry is rejected. The conservative visit budget multiplies
pixel count by BVH node count, enabled ray paths and one traversal plus
each possible shadow traversal. It limits combined input size without
guaranteeing a GPU time budget.

Use the [storefront controls](../development/snapshot-weather-evidence.md)
to assess one diffuse bounce and GGX reflections of diffuse and emissive
surfaces. Inputs use two-sided opaque triangles, interpolated vertex normals,
bilinear base and metallic-roughness maps at mip zero, punctual lights,
sun and a constant environment. There is no recursive specular path,
glass, skinning, normal mapping, clearcoat or volumetric transport.
Reprojection tracks primary visibility only. Moving reflections can lag,
and disoccluded pixels start noisy. Same-resolution accumulation and CPU
readback are for comparison. Interactive presentation, upscaling, production
denoising, pinned consumer fidelity and sustained frame budgets remain open.
