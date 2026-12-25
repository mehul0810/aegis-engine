# Discrete scene history invalidation (#10)

The opt-in serial generic temporal snapshot route now retains a small scene
signature beside its completed-frame placement receipt. Exact clear-color
changes, view visibility-mask changes, selected local-light identity roster
changes and transitions between absent/present explicit atmosphere,
directional light or diffuse probe reset temporal accumulation, even when
the previous and current mesh placements, camera and frame sequence match.
Clear color must be finite before raster encoding. Rejection consumes the
previous history as in the existing admission contract.

This is conservative: scene transitions can require one current-only
frame even when a particular change would not have affected visible pixels.
Only the selected light IDs (bounded at 32, stable ID order) are retained,
not a copy of the scene or GPU resources. Continuous lighting/exposure
changes, topology edits outside the renderer's existing placement checks,
teleports and other semantic discontinuities still require the caller to
advance cameraCutEpoch or explicitly reset/invalidate. This feature neither
establishes disocclusion quality nor changes the native/spatial fallback
or default renderer.

Regression source covers normal consecutive reuse, clear-color changes,
visibility change while the mesh roster is unchanged, invalid color and
recovery. MetalFX availability is checked before the GPU fixture. Tests
and builds have not been executed. Pinned image comparisons, revealed and
specular surface quality, skinned history, physical frame delivery and
two-tier hardware qualification remain.
