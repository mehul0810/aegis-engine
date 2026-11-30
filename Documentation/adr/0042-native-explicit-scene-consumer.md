# ADR 0042 — Native host for an explicit static scene

The existing native host can take a static `NativeStreetScene` with an explicit camera and a
validated mesh table. The driver selects that snapshot instead of starting the street simulation.
Both input paths use the same drawable validation, pass encoder and submission tracking.

All mesh placements in a native explicit scene must name a resource in its table. The gallery sample
loads two trusted local mesh packs through the existing bounded decoder and supplies the camera and
placement data in code. Neither the input meshes nor the camera require game-specific data or editor
interaction. The existing host and samples still own the static street background and window loop.

Tests reject unbound resource handles and read back both registered colors through the native encoder.
The CLI gallery demonstrates the path at the lab scale. General scene files, game-owned input and
updates, showcase-quality authored content and independent pinned integration remain open.
