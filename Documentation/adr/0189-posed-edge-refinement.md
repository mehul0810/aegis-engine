# ADR 0189: Refine indexed surfaces after deformation

## Decision

Keep the source mesh and its animation indices unchanged. A bounded
one-level triangle plan assigns one midpoint per indexed edge and four
triangles per source triangle. The maximum number of derived vertices
including the original stream is 16,384. The derived index count is at
most 49,152. Existing pack limits still apply to the source.

The caller samples both endpoints through the same pose as the base
vertices, interpolates attributes, and may apply a limited point-normal
offset on a two-face interior edge. Keep boundary and split edges linear
to avoid opening UV seams. This costs extra vertex work and adds no new
anatomical landmarks. Enable only for selected assets and include the
same surface in color, depth and shadow passes.
