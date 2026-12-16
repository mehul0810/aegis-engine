# ADR 0212: Keep local appearance and survey primitives independent of scene content

Use a relative camera proxy for lens clearance, a fixed-cost AVP position
sample for animated attachments, and seeded unit-square points for nested
detail. Callers select the rig landmarks, terrain coordinates and instance
budgets. A proxy cannot certify an entire view or a near plane.

Choose one base mip for a bounded group of square maps at setup. Price the
logical texels of the complete remaining chains, including the 1×1 tails.
The RGBA8 slope upload accepts power-of-two sources through 1024 and carries
slope variance into roughness. The R8 path only budgets maps up to 16384.
The caller owns their generation, resource leases and allocation checks.
This avoids throwing away independent material channels to force an
incompatible compression format.

Keep surface functions in the existing Metal library. Use local contact
segments, authored irradiance pairs, planar capture confidence and
relative exposure where the application supplies geometry and lighting.
Cloud weights, aerosol phase and water attenuation are bounded optical
approximations. Camera output transforms belong after reflection sampling.
No new render backend, global quality selection or qualification follows
from these building blocks.
