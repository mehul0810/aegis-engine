# ADR 0186: Local surface and sound response

Keep the opt-in surface library in scene-linear units. A caller can supply a lit
patch, a spherical blocker, a dielectric sheet or a periodic tile pitch without
importing a scene graph. Patch return approximates one diffuse bounce. The
caller owns visibility, incident lighting and the reflected view. The proxy
shadow omits arbitrary occluders. Neither helper traces the scene.

A contact retains up to eight local marks. The caller owns contact detection,
teleport resets and receiver masks. A mono source uses a bounded stereo filter
with distance, listener orientation and caller-provided obstruction. Source
synthesis and output devices belong to the host. This avoids per-game assets,
units or audio device lifetimes in Core. These primitives grant no new hardware
or visual qualification.
