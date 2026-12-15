# ADR 0199: Local water fill and diffuse obstruction

Use two stateless Metal helpers for opt-in material shading. Consumers supply
normalized water level, relative surface height, local drainage and filter
width. The returned coverages describe dampness and standing water separately.
No volume is conserved between pixels. An invalid sample returns dry.

For local diffuse fill, project a spherical blocker onto the receiver hemisphere.
Add the returned RGB to ambient radiance scaled by the returned open fraction.
This approximates a small diffuse emitter or occluder above a surface. It
does not resolve intersections or trace visibility. Invalid or degenerate
geometry returns an unobstructed hemisphere. Callers own the proxy shape,
lighting and count. Both functions have constant work and no resource bindings.
