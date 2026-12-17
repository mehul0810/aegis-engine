# ADR 0215: Sample local diffuse lighting at a world-space receiver

The existing [diffuse probe](0021-diffuse-image-probe.md) stores nine
cosine-convolved SH coefficients in linear RGB. A global sky blend gives
every receiver the same transition, even when a doorway connects a dark
interior and a bright street. A caller can now author a local field and
choose where to sample it.

## Decision

Use one immutable `DiffuseIrradianceVolume` per connected lighting region.
The caller supplies probes in a common world orientation and exposure,
increasing X first, then Y, then Z. Opposite corners are inclusive absolute
`WorldPosition` values. Compute the axis nodes in Double and reject flat,
reversed, overflowing or indistinguishable coordinates. The local grid
places no limit on the size of a game's world.

Each axis has 2 through 16 nodes. Check `requiredCoefficientBytes(dimensions:)`
before building probes. The constructor checks the count and caller's
coefficient budget before retaining the field. At most 4,096 probes cost
589,824 logical coefficient bytes. Source images, array overhead and
aggregate residency need separate accounting. Each lookup searches at most
15 intervals per axis and combines eight neighbours with at most seven
linear SH blends before clamping. No texture or shader variant is added.

With `StreetRenderer` initialized with `diffuseProbe:` and an eligible PBR
path, call `updateDiffuseProbe(from:at:)` on its owner when the receiver moves,
before encoding. One selected 144-byte probe applies to subsequent encodes.
An outside sample or disabled path returns false and keeps the prior
lighting. On leaving a region the caller should select a neighbouring field
or explicitly bind its fallback sky with `updateDiffuseProbe(_:)`.

## Evidence and limits

Run `swift test --filter DiffuseIrradianceVolumeTests`. The CPU checks compare
directional probes with a weighted mix of the source texels within 0.00001
per channel. They cover a distant grid boundary, malformed extents, count
and budget refusal. The 256 × 256 Metal check uses the existing street
simulation and PBR road. It requires a visible pixel change between lighting
states, byte equality to separately supplied probes, unchanged readback on
refusal and a successful return trip. Without Metal the readback is skipped.

All probes are supplied by the caller. Interpolation can leak through walls
if a region spans an occluder. Per-pixel visibility, bake or capture,
dynamic bounce lighting, specular reflections, eviction, physical
presentation and independent consumer qualification remain open.
