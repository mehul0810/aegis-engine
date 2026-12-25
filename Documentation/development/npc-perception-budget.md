# Shared NPC perception budget (#82)

NPCDecisionBatch.advance accepts an optional maximumStimuli bound (0–4096,
default 4096 preserves existing limits). It charges every submitted
stimulus before that actor's perception, including invisible or irrelevant
cues, so at most that many may reach core perception and line-of-sight
callbacks. The existing per-actor 64-stimulus and group 64-actor bounds
still apply. Navigation searches and expansions retain their separate shared
limits. The successful Report includes the submitted count for diagnostics.

If the caller exceeds the bound, the batch throws perceptionCapacity;
actor knowledge, paths, tick and service cursor are not published and
the external applying callback is not invoked. Earlier sensing callbacks
may already have run: they must remain pure. The caller can retry the same
tick with a smaller coherent roster/perception input, or a larger
predeclared budget. The caller owns source event construction, sensor
enumeration cost and fairness of selecting a reduced roster; this is
not a cross-sector routing or visibility acceleration scheme.

Regression source checks two agents sharing one budget, failed commit,
retry at the same tick and reported counts. No tests or builds were run;
independent game integration, sparse/dense routes, timing and memory tails,
despawn/reload and physical qualification remain.
