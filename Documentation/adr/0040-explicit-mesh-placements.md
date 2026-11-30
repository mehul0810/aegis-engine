# ADR 0040 — Place one uploaded mesh multiple times

The explicit scene snapshot can place the existing uploaded decoration at up to 32 transforms.
Keep its shared vertex and index data and the existing mesh-local material handles. Encode each
submesh once as an instanced draw. The directional shadow path uses the same transforms.

Limit transforms to translation, yaw and positive uniform scale. This preserves normals and tangents
under the existing shader convention. Nil preserves the renderer's single identity placement, and an
empty array hides it. A nonempty placement array requires a mesh loaded at renderer initialization.
The street simulation adapter continues to use the identity placement.

Metal tests compare identity output, hide the mesh, and check both materials at both instances.
This contract has one uploaded mesh and does not support a reusable asset table, dynamic resource
upload, collision, skinning, stable motion identity or arbitrary affine transforms.
