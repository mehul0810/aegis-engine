# Confirmed contact sample selection

Issue [#193](https://github.com/mehul0810/aegis-engine/issues/193) – implementation
candidate; no listening or hardware qualification.

The existing `SurfaceStep.contact` remains the sole source of a confirmed
impact cue. Invalid, airborne, duplicate and out-of-order contacts produce no
cue; variation and moisture are advanced only on acceptance. The cue now
also carries the accepted footwear. Do not infer shoe type from gain or pitch
or reconstruct it from a later animation frame.

Construct a game-owned `SurfaceStepSoundCatalog` using stable opaque sample
IDs of actual resident recordings (none are distributed here). Each rule
selects a tuple of material, action, footwear and dry/wet class; classify the
accepted cue's wetness using the configured threshold, including carried film
after leaving wet pavement. A missing material in SurfaceStep keeps its existing
stone fallback. Action and footwear are never inferred from a cue's level.

For one source lifetime retain a `SurfaceStepSoundCursor`. At presentation,
call `select` with the already-confirmed cue. Check the game-owned immutable
resident/validated sample table via the callback; do not load or decode files
inside it. A selected impact carries the original cue ID, local position,
level and pitch. Use `Sound.spatial` with the exact contact height and listener
frame, then hand the selected source recording to the established mixer
admission path. No PCM is generated or mixed by selection. Submit the impact
before optional rustle, at the game's higher priority. If voice pressure is
known, set `allowRustle: false`; do not reserve a slot for it or submit it
when impact admission has failed. Selection never steals voices.

Try the applicable rule first, using the existing four-value variation index
to choose a starting ID and moving deterministically through its bounded set
when a recording is missing or invalid. If wet variants are unavailable, try
the dry rule for the same material/action/shoe, then the explicit global
fallback if present, then silence. Do not retry a silently consumed cue later
when a clip loads. Duplicate or stale cues are refused by the new cursor even
if an event dispatcher retries. Keep separate cursors per carrier, and reset
only at a genuinely new source lifetime; caller-owned save/replay restoration
and exact one-time dispatch across process reloads remain integration work.

Rustle is a separate optional action/footwear mapping. Suppress it when
secondary playback is disabled, no primary is found, or an accepted cue has
zero rustle. Skip a rustle ID equal to the selected impact. Sample mapping has
at most 48 exact rules and 8 rustle rules, each with 1–4 unique sample IDs.
The selection path checks at most sixteen resident IDs, retains no audio
buffers and performs no per-frame content scanning. Duplicate rules, duplicate
IDs within a variant set and invalid moisture thresholds are rejected.
With four resident variants in a single continuing rule, the existing seeded
variation cycles distinct IDs; with fewer, missing samples or skipped
contacts a repeat is possible. This is reproducible variation, not an audible
diversity or no-repeat guarantee.

The authored regression source exercises actual accepted cues, wet/dry,
footwear/material/action mappings, cancelled contacts, seeded repeatability,
missing exact samples/fallback/silence, replay rejection and optional rustle
under pressure. Tests/builds are not executed for this draft. Connect this
selection path to the actual resident-sample table and mixer in an independent
game, then compare matched steps and onset, event counts, repeat rate, voice
pressure, CPU and sample bytes. Real playback/listening, asset integrity,
callback cost and hardware validation remain separate gates under #193 and
#5. No capability promotion is claimed.

### Resident runtime handoff

`AudioCueRuntime.enqueueSurfaceStep` joins confirmed contact selection to its
generation-scoped resident clip table and existing priority queue. It validates
placement and ordering before committing the source cursor. Missing clips
consume the contact silently; a capacity-refused strike does not retry later.
Optional rustle uses a strictly lower priority and is queued only after the
impact is admitted. The caller supplies and owns global event sequence order;
the receipt reports the last consumed sequence independently of contact ID.
The bounded synchronous reference does not provide native audio streaming or
physical listening qualification. Regression source covers missing residency,
invalid placement, duplicate contact, and one-slot pressure.
