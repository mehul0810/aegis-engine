# Opt-in generic scene manual mesh preview

Implementation slice for [#55](https://github.com/mehul0810/aegis-engine/issues/55).
The existing street laboratory has a package-scoped single-mesh preview;
the public generic snapshot renderer has immutable mesh tables.
`SceneSnapshotPreviewSession` provides a direct-pass manual preview owner
for consumers of the public renderer, without changing their game state.

Start with validated meshes, immutable renderer limits and a caller-owned
shared residency ledger. Keep the session on the main actor and capture its
revision before staging a proposed asset. Submit ordinary snapshots through
the session (targets remain caller-owned until completion). A stale or foreign
revision cannot admit a frame or publish a mesh. At a frame boundary, call
`replaceMesh` for a single existing identifier. An unchanged mesh is a no-op;
a new renderer stages all inputs with exactly one changed mesh, preserving
the unrelated inputs, vertex-target relationships, surface policy, LOD
groups and other immutable renderer settings. The existing renderer validates
the new table. The old and staged renderers must fit the same shared ledger;
if validation/allocation fails the previous generation remains usable.
Successful publication advances the session revision only once.

The session holds at most three submitted frames (default two). It refuses a
replacement or close while any prior frame remains unfinished. Completed
frames use the existing renderer retirement barrier before their ownership is
released. Renderer replacement is intentionally conservative: the whole GPU
table is recooked from already validated mesh values, not a selective GPU
upload. It does not preserve transient renderer caches or claim graph,
adaptive/temporal or asynchronous preview support. The game owns cooked-file
validation, authorization, snapshot/gameplay state, and target presentation.

Regression source `SceneSnapshotPreviewSessionTests` exercises overlap
refusal, last-good ledger/identity, unchanged neighbors, stale revisions,
successful replacement and teardown. No tests/build executed for this
draft. Physical frame and two-placement visual acceptance, independent
game integration, cook-to-visible measurement and selective resource
optimization remain open; no qualification promotion.
