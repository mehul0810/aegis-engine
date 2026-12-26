# Opt-in GPU camera focus (#99)

CinematicFocusPass implements the bounded disk filter of CinematicCameraOptics
on scene-linear RGBA16Float HDR with a separate R32Float current-frame positive
linear depth-in-metres image. Zero/invalid depth remains sharp. Depth agreement
prevents a background sample from bleeding across a nearby occluder. Preserve
source alpha and HDR range. The game supplies current depth; normalized Metal
depth cannot be passed as metres.

Call on a retaining command after the appropriate opaque/transparency resolve
and reconstruction when a matching depth image is available, before tone mapping
and native UI. Never filter HUD/text, or depth from another viewport/frame.
An absent focus configuration or refusal uses unchanged source as fallback.
This stateless pass allocates no intermediates, rejects aliased resources, limits
dimensions/pixels, and checks actual output allocation against the caller's grant.
The sample budget is a worst-case number of per-pixel center-plus-neighbor
positions (up to 17); it is not a physical bandwidth measurement.

GPU motion blur remains dependent on current-frame validated per-pixel motion
and surface identity, and layered foreground/transparency focus is unsupported.
The optional pass and regression source require physical image comparison,
performance and independent integration before a production qualification.
No tests or builds were run for this change.
