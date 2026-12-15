# ADR 0193: Local surface and limb helpers

## Decision

Expose bounded Metal functions for surface diffusion, dielectric parallax
and two-link pole placement. All are opt-in. A diffuse filter combines
linear samples with independent normalized channel weights. Consumers
choose chart-local taps, control bleeding and apply visibility. This
is a surface approximation without multilayer light transport.

The dielectric helper gives a relative sample offset in metres under
a planar interface. Limit grazing shifts to one layer depth. Invalid
inputs give zero. The two-link solve returns a joint offset with a
validity lane. Consumers preserve their sampled pose for unreachable,
coincident or ambiguous inputs. This is local joint placement without
a global character solver or a physics constraint.
