# ADR 0195: Local water films and sky visibility

## Decision

Provide three opt-in Metal helpers. A continuous film mask compares water
level with a supplied elevation and filters the boundary using a footprint
clamped to 0.00001 through 1 in the same height units. A single radial
drop returns tangent slopes in metres per metre, fading with age and pixel
footprint. The consumer selects impact locations and owns water supply,
runoff and receiver materials. Neither helper integrates a fluid volume.

Use projected sky visibility for a horizontal surface facing a single
vertical half-plane. A vertical edge at zero distance hides half the sky.
This approximation only attenuates diffuse skylight. It does not trace
shadows or provide a global illumination solution.
