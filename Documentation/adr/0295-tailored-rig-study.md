# ADR 0295: Simulate a fitted jacket and groom separately from the clip

For [#81](https://github.com/mehul0810/aegis-engine/issues/81), keep the
[original surface study](../development/skinned-mesh.md#individual-strands-and-two-cloth-layers-on-the-moving-figure)
as the comparison route. Opt into the [tailored study](../development/skinned-mesh.md#tailored-groom-and-jacket)
to spend another 87 render transforms on hair guides and a garment cage.
Retain the same clip, gameplay skeleton, fixed tick, mesh limits and
skin budget. Use a distinct skeleton ID for the larger palette.

The second SecondarySurface solves displacements over the authored
shape before skinning. This avoids constraining the bend of an animated
elbow as if it were fabric stretch. Anchors move once with the underlying
bones. Keep the existing swept arm contacts on the fringe and chest
panels. Inspect the additional layer against local hulls and sample
the longer cut against both upper legs. This gives bounded deformation
of one fitted garment. It does not solve arbitrary clothing contacts.

Share a simulation only when a change of cut preserves the anchors.
Append the lower band to the existing skin and stage its own resources.
Use a same-dye comparison to distinguish a geometry change from a
material change. Keep pending frames on their original buffers. Report
the CPU palette copy separately from simulation and GPU execution.
