# ADR 0283: Account for snapshot upload staging before allocation

## Decision

For [#4](https://github.com/mehul0810/aegis-engine/issues/4), let a renderer
budget request upload staging on the caller's existing shared ledger. Older
consumers may have reserved zero staging or only one resident slot. Keep those
profiles compatible. A tracking profile without a shared ledger is invalid.
Do not fall back to an untracked upload after a denial.

A single [admission batch](../development/residency-admission-batch.md)
covers the snapshot's resident buffers, textures and estimated upload scratch.
A rejected batch publishes neither reservation. Reserve staging until
the designated mesh and texture upload initializer returns or throws.
The skin pass already charges its own staging on a supplied ledger.
That work can run while the outer charge is live. A subsequent failure must release both outer
leases even when an inner admission rejects the skin. Only the resident
charge follows the renderer and its submitted frames.

Mesh registration is serial. For each mesh, count packed vertices, optional
tangents and the largest generated mip tail. The original texture already
belongs to the caller. Include a conservative allowance for both 256-entry
tables used for linear-light filtering and cutout coverage. A fitted portrait
may require new base levels for associated pigment and packed relief.
Conservatively include the complete atlas and crease chains plus the tables.
Use the larger of portrait upload and the largest mesh upload. Charge these
temporary duplicates against staging and the aggregate estimate. Do not add
another copy to the logical asset total.

The estimate covers named payloads. It excludes allocator rounding, collection
metadata, renderer pipeline caches, game-owned input, animation state and driver
allocations. In particular, neutral-pose evaluation after upload can allocate
separate temporary arrays. Revisit the bound before parallelizing uploads or changing the
packing and reduction algorithms. The [snapshot route](../development/snapshot-route.md#shared-residency-4)
also samples heap layout, process footprint and Metal allocation separately.
Actual system-pressure recovery requires an observed elevated signal, shedding,
a later normal delivery and a verified recovery of optional demand.
