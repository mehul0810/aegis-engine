# ADR 0280: Retain partial coverage on paired portrait strips

## Context

A tapered eyelash can pass between samples. Filtering after rasterization
can soften the change between frames. A missing sample still loses the
strand. Broadening the mesh itself would also thicken its shadow.

## Decision

Offer explicit strip selection on the serial, source-backed BGRA sRGB
multipart renderer. Keep geometry, deformations and shadow casters intact.
Project the opposite edge of each posed pair. Pad the visible silhouette
by at most 1.5 raster pixels on each side along the chord. Interpolate
signed distance and the original radius. Estimate the area overlapping
a pixel from the perpendicular distance to the centre line. Bound that
footprint by the available padding when the chord is nearly parallel
to the strip. This follows
the conservative rasterization idea in [Fast Prefiltered Lines](https://developer.nvidia.com/gpugems/gpugems2/part-iii-high-quality-rendering/chapter-22-fast-prefiltered-lines)
with an analytic interval estimate.

Require adjacent vertex pairs. The two triangles of each quad are
`[a,a+1,a+2, a+2,a+1,a+3]`, starting at zero. Advance by two for
a shared pair or four to begin another strip. Cover all vertices.
The caller supplies one solid dielectric material per selected part.
Use either plain metallic-roughness without a map or a portrait fibre
with a constant, opaque base tile up to 4 × 4. If a region is assigned,
it must be eyelashes or brows and lashes. A malformed selection fails
before residency admission.

## Consequences

Draw the selected strips in submission-plan order after opaque geometry.
Combine their colour with the visible surface using hardware blending.
Both attachments must be cleared or loaded before blending. Alpha and
opaque depth are preserved. Callers needing opaque lash depth,
cutout cards or glazing must keep the ordinary path. No additional target,
draw, motion history or per-frame geometry is required.

Keep each selected strip in front of the camera. If a strip can cross
the eye plane, use the ordinary path to avoid expanding a clipped edge.
The technique approximates tapered strips. Joined tips, end caps and overlaps can
still vary with angle. It does not sort intersecting translucent objects
or improve resolution of the original shadow map.
