# Sector foliage placement and detail plan (#86)

FoliagePlacementPlan builds on the existing FoliagePatch recipe (including
its stable per-cell ranks and wind), WorldPosition and bounded sector
payloads. It is a CPU placement and selection interface, not a second
streaming manager, mesh loader, renderer or physics world.

A consumer supplies validated species metadata, the global cell lattice
layer identity, a reference cell's minimum corner in the admitted
sector's world coordinates, spacing and a same-generation terrain height
query in local metres. Checked relative integer offsets preserve local
placement precision even for distant cell IDs; roots must round-trip
within one millimetre of the intended local offset. Invalid ground or
species refuses the whole prepared patch. The layer/cell pair identifies
one plant, not a renderer handle. Keep the same grid, seed, mask and
terrain generation for adjacent patches and re-creation. Duplicate cells
across simultaneously selected patches are the host's responsibility.

Each species supplies game-owned near, canopy and billboard mesh IDs
(canopy/billboard may fall back to the preceding mesh), a bounded wind
response and optional root-space collision proxy. The visual plan
selects distance bands with complementary weights in nonoverlapping
transition ranges and fade-out at the edge. A consumer may implement
stable dither or other qualified crossfade using the identity.
Lowering the original placement recipe's visual retention leaves
surviving roots unchanged. Near-first draw grants count each
representation, including the two entries of a transition; when one
slot remains, use the dominant mesh. Pressure can cause visual popping,
so the qualified renderer must measure the actual fallback.

Collision selection uses a separate game-owned observer, not the
visual camera or retained visual subset. Wind moves visual tips but
does not move root or proxy. Insufficient granted proxy capacity throws
before returning a selection; do not silently remove required collision.
The consumer owns add/remove transactions and physics retirement for
actual proxy bodies. Under streaming, keep authoritative collision live
until the next complete generation can replace it.

No per-patch more than 4,096 source entries are prepared; work is bounded
by that count, at most 8,192 draw entries and 4,096 collision metadata
entries. Existing WorldSectorWindow/WorldSectorStream owns admitted
generations and declared bytes; this value does not acquire GPU or
physics resources. The game must cap active sectors, account for actual
mesh/proxy residency and globally grant draw/proxy budgets.

Regression sources cover adjacent partitions at distant coordinates,
exact-window load/evict/reload, same-time wind, continuous crossfade
weights, pressure fallback with independent root collision, and invalid
height/species/distance/coordinate admission. Tests were not run for
this draft. #86 remains open for an independently pinned game, actual
instanced alpha/canopy/billboard rendering and collision installation,
moving-shot visual continuity, overdraw, allocation, GPU/CPU tails and
physical qualification. No capability promotion.


### One budget for the active resident roster

At the accepted sector-window transition, use
`FoliagePlacementPlan.merging(plans, maximumInstances: grant)` to
construct an immutable roster from at most 64 foliage plans and 4,096
total plants. Duplicate layer/cell identities (including an old and
replacement generation) or exceeding the caller's active limit fail
before publication. A deterministic layer/row/column order makes
proxy output independent of residency completion order; equal-distance
draw ties also include layer identity. Call the existing `select` once
on the merged roster so all plants share one nearest-first draw budget
and independent proxy admission limit. This does not preallocate new
GPU/physics resources or bound the total game world, and does not replace
the owning sector transaction. Regression source covers split/merged
equivalence, reversed generations, duplicate identity, global pressure,
and distinct layers. Native instancing and qualified physical evidence
remain open; no tests were executed in this pass.
