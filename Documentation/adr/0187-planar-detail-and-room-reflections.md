# ADR 0187: Planar detail and room reflections

Expose two opt-in Metal functions in the existing shared surface library.
Callers provide decoded tangent normals, projection axes and local bounds.
An invalid tangent frame retains the geometric normal. An invalid room
intersection has zero validity so the caller can keep the distant probe.
Parallel rays ignore the parallel slab, including at its boundary.

The box hit supports local reflection placement. The caller owns the
radiance, visibility, filtering and fallback. This approximation cannot
resolve arbitrary geometry. No texture, scene binding or default path changes.
