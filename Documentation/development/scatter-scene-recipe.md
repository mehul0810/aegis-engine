# Version 1 progressive terrain scatter into scene prefabs

This implementation slice tracks [#151](https://github.com/mehul0810/aegis-engine/issues/151).
`ProgressiveScatter2D` produces local samples and `SeededSceneV1` produces
stable, hashed prefab generations from explicit placements. The new
`ScatterSceneRecipeV1` connects those existing operations so a procedural
content consumer does not need to hand-author or repeatedly allocate all its
placement inputs.

A recipe identifies one caller-owned patch origin, positive XZ size in metres,
seed, nonzero source revision, nonzero first copy ID, uniform positive scale,
orientation, and bounded relative Y height. The caller defines the world
extent and patch spacing; each local recipe axis is limited to 1,000,000
metres. Build a candidate prefix of 0...256 with a separately declared
instance budget. The game projects each local XZ candidate using its terrain
and returns a relative height, or nil to omit a sample (for example, a road
or building footprint). A non-finite or out-of-bounds height rejects the new
generation. No post-projection jitter is applied.

Each copy's identifier is the reserved first copy ID plus the candidate index;
excluded candidates are not replaced. This preserves the positions and IDs of
surviving copies across progressively increased/decreased detail, independent
of patch load order. Games must reserve disjoint copy ID ranges per patch.
Terrain queries must produce deterministic results for the same source and
sample. The consumer retains the last successful `SeededSceneV1` generation
and passes it as `previous`; the existing generator compares placements and
reuses unchanged copies for unchanged source revision, seed and prefab. Its
existing SHA-256 describes the emitted instances and source provenance, not
the consumer's scene rules or the entire recipe.

All terrain queries are bounded by candidate count; admitted placements by the
instance budget. Invalid IDs, dimensions, height, budget exhaustion and
cancellation reject a replacement without publishing partial results. The
immutable result is the normal scene-prefab output and can be passed to
existing scene submission by the consumer. The game owns terrain querying
cost and must bound that callback; the recipe cannot interrupt an
already-running callback. Physical spacing, clearance, LOD selection and
collision remain game-owned.

Regression source covers deterministic fresh/incremental generation, terrain
edits, excluded samples, stable identity/detail, capacity, malformed input,
cancellation and recovery. Suggested command on a supported host:
`swift test --filter ScatterSceneRecipeTests`. No test/build executed for
this draft. Measured runtime/memory, representative terrain/scene consumer
validation and qualification evidence remain outstanding under #151.
