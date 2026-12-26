# ADR 0277: Round selected skin edges across mesh partitions

## Context

A rounded surface can cross texture charts or parts with separate
index buffers. Splitting only one side leaves a crack. Keeping every
split edge straight preserves the join but can leave an angular outline
in close-up. Refining every triangle can exhaust a small part's budget.

## Decision

Offer a [neutral mesh operation](../../Sources/Core/SkinPatch.swift)
separate from the existing all-or-nothing single patch. Count geometric
edge uses across every supplied part, even outside the selection. Admit
only a continuous two-sided edge with a common deformation row. Rank
the cubic edge midpoints by squared deviation from the chord, breaking
ties by part and original edge order. Reserve the vertices and triangles
of a pair together. Keep each chart's own UV and material.

The midpoint uses the edge construction from
[Curved PN Triangles](https://alex.vlachos.com/graphics/CurvedPNTriangles.pdf)
by Vlachos, Peters, Boyd and Mitchell. Project the chord onto each
endpoint tangent plane and evaluate the resulting cubic at one half.
The caller limits both displacement and new vertices. Share the
existing stored-position cap, child orientation checks and mesh
validation. Keep the original single-patch policy and the renderer
unchanged.

## Consequences

The fit requires bounded temporary edge tables and sorting at setup.
Its output uses ordinary indexed skinning with a larger vertex and
triangle count. It needs neither a runtime tessellator nor a new
asset format. This samples edges only. It cannot infer anatomy, locate
omitted neighbours, resolve intersections or keep independently
authored corrective motion coincident. The [caller](../development/character-lab.md#rounding-a-curve-across-mesh-parts)
owns those checks and the fallback.
