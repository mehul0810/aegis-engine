# ADR 0200: Bounded local illumination and highlight response

Offer opt-in Metal functions in the existing surface library. A six-face
ambient cube interpolates nonnegative diffuse radiance using squared
direction cosines. The consumer supplies the probes and spatial blend.
A single panel intersection in receiver coordinates provides a bounded
local reflection with an explicit miss for environment fallback. These
functions neither bake lighting nor trace arbitrary geometry.

The SDR shoulder operates on scene-linear colour with a caller-selected
exposure in stops. Hue is preserved by scaling all three channels together.
It is independent of transfer encoding and HDR presentation. Invalid
directions or selected radiance inputs produce black or a miss. Unselected
probe lobes are ignored. No extra resources or history are required.
