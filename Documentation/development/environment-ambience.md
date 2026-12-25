# Environment ambience control (issue #195)

This opt-in AegisCore feature is a listener-local control plan, not a native
loop player. No recordings, audio generation, streaming, or real-time callbacks
are included. It does not change existing paths or raise capability maturity.

## Ownership and units

- Share the existing `EnvironmentState` from `EnvironmentTransition`; rain
  intensity is independent of surface wetness and day fraction.
- The game resolves open/carport/indoor geometry and passes normalized open
  and canopy fractions whose sum is at most one. The remainder is indoors.
  For a corridor, use a continuous spatial blend rather than toggling zones.
- The game supplies authored gain/transmission controls and an immutable zone
  catalog containing up to eight unique nonzero stable source IDs per role.
  A seed selects one variant per role once per listener/zone session.
  Missing roles remain silent. Keep the catalog ordering stable for replay.
- The game provides crowd density and the fraction of its attenuated budget
  currently represented by admitted, faded nearby voices. Distribute the
  returned nearby gain among those emitters and apply their own spatial
  controls. This is allocation of linear amplitude, not a perceptual loudness
  measurement or a guarantee of summed signal headroom.

## Blend contract

Seven fixed roles cover daylight/night exterior, room tone, open/canopy/
interior rain and distant crowd. Authored transmission permits exterior
ambience and sheltered rain to remain audible indoors. Constant targets
integrate exponentially on the accepted simulation timeline. Door reversals
start from the existing smoothed state; a first sample or explicit cut snaps.
Invalid input returns nil without modifying state. The caller may pause
smoothing by passing zero elapsed time.

For example, with crowd level 0.6, density 1 and outdoor transmission 1,
the full crowd budget is 0.6. If nearby voices currently represent one
quarter, the distant layer is 0.45 and the nearby allocation is 0.15.
Partitioning the smoothed envelope after interpolation avoids retaining
that local allocation in the distant layer during a transition. A zero
nearby share restores the whole available budget to that layer. When a
source is absent no arbitrary audio is substituted.

Reuse the same control instance throughout a street-canopy-room route.
Stable IDs remain present even at zero gain so the consumer can update
playing loops instead of restarting them on threshold crossings. The caller
decides whether to retain muted nodes or release them under resource pressure,
subject to its own bounded resident buffers and playback continuity policy.
The plan contains at most seven IDs and does not admit, fetch or allocate
audio data. Its work and control storage do not depend on the world population.
Advance outside the real-time callback. Existing `SpatialAudioCue`,
`DirectSoundPath`, `EarlyReflections` and any qualified native backend
continue to own per-source spatial playback, obstruction, reverb and mixing.
`AudioCueMixer` is a short-clip one-shot reference, not a loop backend.

## Remaining validation

Regression source covers stable IDs, seeded variation, independent rain/time/
crowd controls, street-canopy-room targets, subdivision and doorway reversal,
ownership split, invalid inputs and absent layers. Those tests were not
executed in this draft. Keep #195 open: integrate with admitted emitters and
bounded asynchronous loads in an independent pinned game, prove actual loop
continuity and teardown across rapid streaming/pressure changes, freeze
workload/timing/memory budgets, and measure CPU, callback underruns, resident
bytes, audible transitions and source positioning on the declared hardware.
