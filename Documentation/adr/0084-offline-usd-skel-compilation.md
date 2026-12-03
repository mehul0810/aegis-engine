# ADR 0084: Compile a bounded UsdSkel subset offline

Games need an interchange step for authored skeletons while the runtime already
accepts a bounded rig pack. The compiler reads an explicitly selected Mesh,
Skeleton and SkelAnimation from a trusted local single-layer USD stage using
installed OpenUSD Python bindings. It converts axis and units, remaps skin and
animation joint orders, checks the inverse-bind contract, and emits the existing
pack. Mesh vertices and vertex UVs retain source order. A game assigns the
skeleton identity and owns playback.

The offline tool rejects unsupported bind and transform configurations instead
of producing a different pose. It enforces source, geometry, rig, keyframe and
output limits and creates a new file without overwriting an existing export.
OpenUSD opens the authoring file before content limits can be applied, so this
path is restricted to trusted local input. The runtime has no USD dependency.

Synthetic stages exercise conversion, remapping and refusal cases, and the
resulting two-joint asset can run through the existing native Metal skin test.
Materials, textures, scene composition, skinning methods other than classic
linear, blend shapes and general DCC compatibility require additional work.
