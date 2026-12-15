# ADR 0190: Attach rigid detail to a sampled surface

## Decision

Use three non-collinear points from the same animation sample to transport
a rigid attachment. Rotate bind offsets and normals with the posed basis
times the transposed bind basis. Translate offsets from the posed first
point. A zero basis indicates invalid input. The caller supplies a fallback
and decides when to use the detailed draw. This supports rigid detail only.

Keep existing scene and embedded texture limits. A separate external
power-of-two RGBA8 source permits an explicitly budgeted mip chain through
4096 square. Only the exact base level is read. Consumers must also account
for staging, GPU allocation overhead, geometry and concurrent resources.
