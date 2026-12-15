# ADR 0191: Preserve cross sections and normalize diffuse wrap

## Decision

Offer two opt-in surface library functions. Interpolate a signed angle in
a joint plane before rotating offsets and normals. Clamp weights, and
use identity for invalid input or angles outside a half turn. A rigid
cross section keeps its radius. This does not guarantee volume across
sections with different weights.

For diffuse light only, use independent bounded RGB widths. The integral
of max(0, cosine + width) over the sphere is pi times (1 + width) squared
for widths between zero and one. Divide by that squared factor to match
the unwrapped cosine integral. Invalid arguments give zero. Consumers
provide widths and apply visibility. This approximates local scattering
without spatial transport, measured skin parameters or thickness data.
