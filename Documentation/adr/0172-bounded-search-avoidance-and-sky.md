# ADR 0172: Resume navigation searches and render an optional sky

## Status

Experimental work toward #82, #83 and #84. This does not qualify the engine
for a production game or promote its capability maturity.

## Decision

NPCDecision retains the breadth-first search frontier across ticks. Each
call expands at most the caller's allowance. A zero allowance pauses the
search. Changing the observer cell, target or grid revision starts a new
search. Unloading the grid discards it. At most 4,096 cells can be retained
per agent, so consumers must budget their active agents and release them on
despawn. Revisions uniquely identify loaded grid content.

NPCLocalAvoidance considers up to 64 caller-supplied moving discs and 18
candidate velocities. It predicts closest approach over a bounded horizon,
returns an explicit blocked or already-overlapping result and uses stable
ordering for ties. Callers supply the complete current neighborhood and are
responsible for static boundaries, collision response, and coordinating
simultaneous agents. This is not a crowd simulator or a guarantee against
collision when predictions or inputs change.

ProceduralSkyPass draws an authored linear-light gradient and optional sun
before opaque geometry. A caller must preserve the color attachment when
encoding the scene. It works on a frame-owned encoder or a retained command
buffer and is opt-in. The weather Metal check exercises the frame-owned path
and confirms deterministic sky and scene composition. The physical sky,
clouds, view-dependent scattering, and consistent environment reflections
remain unimplemented.

## Validation and limits

NPC regressions cover small incremental budgets, invalidation, input errors,
continuous closest approach and ordering. Sky tests check direction, camera
rotation, sun intensity and input validation. Run swift test, swift build -c
release, Scripts/compile-metal-shaders.py and the release
--snapshot-weather-check. These checks use an engineering fixture. They do
not establish the quality, scale, performance or behavior of a game consumer.
