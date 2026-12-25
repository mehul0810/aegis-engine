# Transactional cinematic playback

Implementation slice under [#149](https://github.com/mehul0810/aegis-engine/issues/149).
The existing `CinematicTimeline` describes cuts, an absolute played-frame
cursor, pause/interruption semantics and one-shot markers. A consumer that
changes cameras, animation, sound, captions and gameplay markers together
must not advance its cursor if a binding or effect cannot be committed.

The optional `CinematicPlaybackSession` uses the same timeline; it adds no
clock or media generation. Its constructor validates every authored shot
against a bounded game-owned manifest (up to 1,024 nonzero typed IDs).
It starts a fresh, interrupted lifetime at frame zero with no active bindings.
Explicit resume admits the initial shot.

Call `apply(_:commit:)` on the owner thread for absolute-frame advances,
seeks, pause/resume, interruption, skip or restart. Every operation stages
the candidate timeline, before/after samples, typed binding acquisitions and
releases, and crossed markers. Unchanged IDs remain acquired. Even when an ID
is unchanged, the after-sample carries the actual shot index and local frame
for state synchronization. A paused timeline retains bindings and its still;
interruption, completion and skip release bindings. Restart rearms markers
as in the existing timeline. Forward seeks suppress skipped markers; backward
seeks do not rearm them.

The game performs a synchronous atomic transaction in the commit callback:
admit the new bindings, stage effects/marker deliveries and release no-longer
needed bindings; publish only when every part can succeed. If it throws, it
must leave its resources/effects unchanged. The session does not advance the
candidate timeline or consumed markers on an error, so retry reproduces the
same delta. It deliberately cannot reverse partial external side effects or
provide durable process-crash exactly-once guarantees. Effects and lifetime
identities remain game-owned.

Catalog membership does not promise resident resources; the commit callback
may reject unavailable resources, and preload stays in the existing game
resource pipeline. A transition contains at most four acquisitions and four
releases, a bounded maximum of 256 crossed markers, and uses the timeline's
binary-search sample. No media work is performed in this controller. The
consumer must bound its own transaction cost and handle retention.

Regression source covers initial refusal/admission, exact retry at a cut,
resource retention across cuts, completion and pause/interruption, marker
high-water semantics, typed catalog validation and restart. Suggested host
command: `swift test --filter CinematicPlaybackSessionTests`. Existing
`CinematicTimelineTests` remain the direct compatibility suite. No tests or
build executed for this draft. Independent native camera/animation/dialogue
consumer integration, resource measurement, declared workload performance
and physical synchronization/qualification under #149 remain open.
