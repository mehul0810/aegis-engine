# Static mesh bootstrap format

This is an internal v1 format to move one authored static prop through the complete game-to-Metal path. It is not glTF, a stable SDK, a world format, or a PBR material system. A future Blender/glTF import path should compile to validated runtime data.

The file contains a version number (1), `vertices` (each row is world position X/Y/Z in meters and unit normal X/Y/Z), `indices` (unsigned zero-based integers, one triple per triangle), and `linearColor` (linear RGB in [0, 1]). One opaque mesh and one tint are supported per scene. Do not include texture paths, scripts, or executable materials. File bytes, vertex counts, indices, positions, normals, color and triangles are checked before GPU allocation. Props are decorative; collision remains a separately authored world concern.
