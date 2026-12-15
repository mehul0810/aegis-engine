# ADR 0192: Bound pose and highlight corrections

## Decision

Expose two optional Metal helpers. Consumers can add a radial correction
to blended offsets that share an origin. It preserves the blended direction,
adds at most 35 percent of the blended length and obeys the caller's tighter
distance cap. It returns zero for degenerate blends and endpoints. It does
not infer joints, constrain contact or replace skeletal animation.

Use a convex combination of two GGX distributions for a surface with a
broad highlight and a narrow one. Both share the caller's Fresnel, visibility
and normal. Clamp perceptual roughness to 0.12 through 1 to limit the peak.
This is an approximation without spatial scattering or a second clear layer.
