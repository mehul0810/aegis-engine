# Generation-safe wet track submission

Issue [#192](https://github.com/mehul0810/aegis-engine/issues/192) – implementation
candidate, not physically qualified.

Keep one optional `SurfaceTrackPool` per active simulation owner. Admit one
source per shoe or tyre; do not share film between multiple feet or wheels.
Each successive contact still goes through the existing `SurfaceTrack`,
`SurfaceStep` and `SurfaceTransfer` path. Supply the accepted receiver's
weather/shelter film, confirmed grounding and the game-owned increasing contact
ID. A successful strike exposes the same cue identity and local position for
splash placement and playback metadata. The renderer and game physics remain
separate: dropping mark submissions cannot change traction or moisture.

Admit receivers from actual resident `WorldSectorManifest` values. A
retirement callback must unload the old receiver handle before admitting the
new generation. The private lifetime token distinguishes repeated load/unload
even if the content generation ID is reused; stale handles cannot deposit or
remove marks. Absolute contact positions must be contained in the accepted
manifest. As the camera moves, query marks relative to the current origin;
out-of-window marks remain anchored until age, eviction, source removal or
receiver retirement. Removing a source or teleporting it discards its marks
and film; recreating the same game ID generates a fresh handle. A distinct
pool has a game-selected unique namespace; do not reuse it across independent
pool lifetimes with outstanding handles.

The pool admits up to 256 active sources and 256 active receivers, with lower
caller limits. Each source retains the existing eight-mark cap. Submission
returns at most the requested caller-selected number, strongest marks first
with stable source and contact IDs as tie-breakers. Optional detail can
submit zero without side effects. Candidate collection and sorting are
bounded by the admitted source count times eight; this is not a GPU-time or
physical memory measurement. Invalid input and budget refusal do not mutate
the accepted source state. No engine-wide world size restriction is added.

The authored unit fixtures check independent carrier moisture, exact contact
identity/placement at a large absolute origin, pressure without state
changes, retirement/reload, stale source and receiver rejection, fading and
reprojection. Tests/build have not been executed for this cloud draft.
The native renderer must still submit actual decals on matching surfaces
at contact positions, including tyre and shoe profiles, then compare visible
alignment, drying, sector transitions and GPU/memory budgets with an
independently pinned consumer. No Level 3 promotion or issue closure.
