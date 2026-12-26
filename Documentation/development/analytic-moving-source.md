# Moving analytic visual cues (#98)

The particle pass now supports a constant world-space source velocity over the
live interval. Supply the source's current position at each frame tick and a
fresh velocity. A particle starts at source position minus age times source
velocity, then travels with the independent authored world-space ballistic
velocity, seeded variation and acceleration. This avoids dragging previously
born particles behind a steadily moving source, without storing per-particle
positions. The culling sphere encloses both source displacement and independent
ballistic displacement. Zero source velocity preserves stationary behavior.
For nonlinear motion, use a new emitter with its own lifetime at path segments
or keep the stationary source contract; this is not arbitrary recorded motion.

The shader now incorporates both halves of the full ordinal in its variation
seed and handles carry across the low word boundary. The pass also refuses
non-standalone color/depth attachments to avoid hidden alias assumptions.
No extra buffers, sorting state, or draw count are introduced. Space and
frame identity remain the caller's responsibility.
Tests are source-only; physical replay, visual motion, actual GPU cost and
independent integration are still required. No tests or builds were executed.
