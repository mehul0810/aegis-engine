# Dynamic camera-index refit (#9)

The existing camera-index hierarchy can now refit leaf and internal bounds
in reverse tree order instead of sorting the same active roster again.
`SceneSnapshotRenderer.refitCameraIndex` accepts an immutable previous index and
new snapshot; actor, entity and mesh identifiers must match in original order,
renderer and local frame must be unchanged, and bounds must remain valid.
Otherwise use `makeCameraIndex` or the renderer's existing scan path. The prior
index is untouched and remains valid only for its original snapshot.

Refit is optional and does not hide any sphere accepted by the exact leaf
frustum predicate. It reuses deterministic leaf order, updates every bound,
and has the same retained logical-size estimate. Moving many actors can worsen
tree pruning: use reported node/sphere tests and measured build/refit timings to
decide when to rebuild. No automatic heuristic, occlusion or GPU submission is
enabled. Registering a new mesh or changing local origin/roster requires a new
index. Preserve the existing LOD hysteresis.

Regression source exercises moving/rescaled spheres, scan parity, retained
prior behavior, refused identities and invalid bounds. Native dynamic render
and shadow views, prolonged dense-scene quality, GPU occlusion, timings and
independently pinned physical qualification remain unverified.
