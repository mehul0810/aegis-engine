# ADR 0201: Directional fiber response

Consumers can use `aegis::fiber_lobe` in the shared Metal surface library
to weight highlights along a fiber axis. Project the axis onto the tangent
plane and evaluate the half-vector slope with independent across and along
widths clamped to 0.06 through 1. The unitless result includes incident
cosine and is bounded by one. Degenerate frames and backlighting give zero.

The consumer supplies orientation, light colour, visibility and material
weights. This approximation does not model transmission or multiple scattering.
The default renderer stays unchanged. InteriorResponseTests checks the two
principal axes, orientation reversal and invalid inputs on Metal.
