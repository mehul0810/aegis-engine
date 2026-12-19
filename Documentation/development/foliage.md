# Seeded foliage patches

`FoliagePatch` recipe 1 is a CPU placement reference for [#86](https://github.com/mehul0810/aegis-engine/issues/86)
and [#151](https://github.com/mehul0810/aegis-engine/issues/151). The game owns the
grid layer, spacing, terrain projection, species assets and seed. Supply a
row-major mask ordered by increasing X then Z. Each entry names one of up to
64 distinct species and a density in thousandths. Keep the recipe version,
seed, mask, layer and grid mapping together when rebuilding content.

A patch covers 1–4,096 cells. The first cell plus the rectangular extent
must fit in the chosen signed grid coordinates. These coordinates are local
to the game-defined layer. No world extent is implied. The candidate count
is exactly the mask area. A full-detail budget of 0–4,096 instances applies
before thinning. An overfilled patch throws without publishing a partial
result. Retain the previous generation or retry with a smaller patch.

Within a layer the cell pair identifies the plant. Use disjoint half-open
cell rectangles when streaming adjacent patches. Each candidate lies in
the central three quarters of its cell. Apply its fractional XZ offset
before scaling by cell spacing. Use integer cell differences to a nearby
origin to retain precision. `instances(retainingPermille:)` filters by a
stable rank. Retention is a threshold, not an exact population quota.
Dropping detail preserves the positions and species of retained instances.

Pass the same weather and total simulation milliseconds to `bend` after
a load or origin change. The visual tip follows the horizontal wind with
an eight-second gust repeating every 64 cells. Magnitude saturates at
10 m/s. Do not move collision roots or change placement with this signal.

Run `swift test --filter FoliagePatchTests`. The seeded strip must match
exactly across two partitions and four detail thresholds. The two adjacent
plants straddling cell zero must differ by less than 0.062 m in the test
gust with a 1 m tip limit. The sector window must return to zero declared
bytes and reproduce offsets on reload. This does not validate renderer
submission, collision, perceptual transitions, GPU cost or an independent
game workload.
