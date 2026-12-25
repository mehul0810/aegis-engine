# Adaptive cadence lifecycle invalidation (#119)

The opt-in MTKView cadence controller now discards a promoted 120 FPS
request immediately on drawable resize and applies the lowered request
even inside the existing hardware-poll interval. Resize does not force a
hardware query every draw. The next new sample window starts with fresh
timing evidence. Old callback windows remain isolated.

The generic and street native delegates now also invalidate adaptive
cadence on backing-configuration, display, fullscreen, minimize/restore,
focus loss and occlusion transitions. A resumed visible window polls its
current limits before earning new high-refresh headroom. Fixed cadence has
no controller and is unchanged. This only requests presentation cadence;
it does not change fixed-step simulation, actual display refresh, or claim
a measured fresh frame rate. Existing captured display/replay interruption
checks remain independent.

Regression source checks the immediate resize downgrade even inside the
poll interval. Tests/build not run. Physical monitor moves, variable refresh,
fullscreen and resume pacing, callback timing, input latency and packaged
consumer evidence remain outstanding. No Level 3 promotion.
