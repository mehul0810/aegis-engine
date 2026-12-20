# ADR 0223: Trace a full UHD image and reproject deformed triangles

## Decision

Extend the [serial lighting reference](0222-trace-reconstruction.md) with
an explicit `native4K: true` allocation. This accepts only 3840×2160,
scale one, on a unified memory device reporting at least 4 GiB recommended
working set. The working set recommendation is an admission filter. It
cannot guarantee available memory. The original dimensions and twofold
reconstruction remain separate choices.

Every native sample uses full-size primary visibility, radiance, hit
guides and resolve. The twelve textures use 136 bytes
per input pixel at scale one (five RGBA32F and seven RGBA16F textures).
That is 1,128,038,400 logical bytes for UHD, excluding alignment, mesh
data, CPU readback, captures and allocation overhead. Every trace command
retains the 150 billion node-visit ceiling. Native UHD allows up to 256
synchronized row groups. The filter reads the complete image so its
neighborhoods cross group boundaries.

## Transport and motion

* `opacity` assigns constant coverage to any registered mesh. A ray
  composites up to eight nonzero transparent triangle hits in increasing
  depth order, with an opaque ninth endpoint. Zero coverage consumes no
  layers. Shadow rays multiply transmission, counting exact shared depths
  once. Coincident faces have no separate depth ordering. Transparent
  foreground uses emission and an environment approximation. The first
  smooth dielectric layer can trace one additional scene reflection. Opaque
  endpoints keep direct and indirect lighting. Mixed pixels reject temporal
  history. Do not combine this path with the analytic glazing sheet.
* `denoiseReflections` changes the four stratified samples selected by
  `stableReflections`. With `spatialFilter`, eligible glossy dielectrics
  use local contrast-weighted taps inside the same triangle. Sharp mirrors
  and textured metals bypass that filter. Uniform rough metal can share
  radiance within its triangle.
* `edgeAntialiasing` detects staircase corners from horizontal and vertical
  changes in primitive ID. It mixes two adjacent colors and discards
  history at mixed corners. This targets diagonal motion at native scale.
  Coplanar triangle seams may also trigger the filter.
  A texture edge within a triangle and subpixel geometry missed by primary
  rays remain outside its scope.
* `skinnedHistory` retains the previous vertex positions for a compatible
  topology and unchanged UVs. Current-hit barycentrics locate the corresponding prior point
  before projection. Primitive, depth, separation and reflection checks
  still apply. On a deformation frame, clamp color and limit history to
  four samples. Placement changes, cuts, missed frames, incompatible
  settings and invalid input still restart history.

## Consequences

This approach trades memory and serial GPU work for a reproducible native
reference. It does not select a new default renderer or qualify a display
cadence. See the [storefront checks](../development/snapshot-weather-evidence.md).
