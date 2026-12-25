# Connected-region diffuse selection

This bounded opt-in issue #74 slice uses existing trilinear
`DiffuseIrradianceVolume` samples in the actual snapshot renderer's view-wide
E/pi shader input. A game supplies a generation of up to 64 named regions,
explicit traversable connections and a budget for coefficients. No proximity
search or automatic blend through walls is implied. On each view submission
resolve the current region and receiver, or an explicitly connected region
transition; submit the returned view in the unchanged RenderSceneSnapshot.
A missing interior-transition destination keeps the sampled source; a missing
current source, unknown connection, invalid weight, stale generation or
missing endpoint returns the current generation's fallback (or nil to select
the existing ambient shader path). Old view coefficients never silently
persist when a generation changes.

Resolution samples at most 16 nodes with no per-pixel work or new attachment.
The caller owns streaming, generation assignment and releasing old sets;
retain only the needed immutable generations within its overall resident
budget. Logical coefficient bytes do not include Swift overhead or live copies
in outstanding snapshots. Region IDs and connections are game-authored, not
inferred spatial visibility. This is view-wide diffuse selection, not per-object
or per-pixel light transport, specular probe sampling or new ray tracing.
Screen-space reflection fallback, moving-caster image comparison, exposure,
GPU tails and independently pinned physical-tier qualification remain open.
Regression source compares coefficients, connection rejection, stale generation
and eviction; tests have not been manually run.
