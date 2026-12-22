# ADR 0258 — Adapt one serial snapshot view before tone mapping

## Decision

For #130, let a game opt into `AegisMetal.AdaptiveSceneResolution` with
its HDR `SceneSnapshotRenderer`, shared residency ledger and a positive
GPU budget in milliseconds. The game owns the sRGB output and the frame.
Call `encode` with one snapshot and view, encode native overlays, then
submit. Abandon a failed frame. Use one instance per view on one render
thread. The adapter refuses overlap without waiting. The existing direct
and temporal renderers are unchanged.

The output must be a single-sample BGRA8 sRGB render target, at most
4096 pixels per axis and 8,388,608 pixels total. The existing
`AdaptiveResolution` policy uses only the previous completed command's
GPU interval. Keep unrelated GPU work and waits off that command.
Missing timings break streaks. Four over-budget intervals reduce both
dimensions to 75% then 50% when divisible by four. Other even extents
step directly to half. Odd extents stay native. Games that need a higher
floor can supply `minimumScale: .threeQuarters` to the renderer adapter
or policy. This keeps both axes at least 75% of output, staying native
when exact three-quarter dimensions are unavailable. Existing initializers
retain the half-size floor. A rise needs 30 qualifying
intervals with headroom for the larger area. Pass `allowIncrease: false`
under pressure and `reset: true` on a cut. A resize restarts at native.

Keep native HDR and depth available. Reserve each new texture before
allocating, including the spatial pass output. Budget for old and new
generations during a change. A rejected resize leaves the old size usable.
A denied spatial generation returns to native until reset or resize.
The frame retains the selected generation through completion or abandonment.
The adapter observes submission resources without keeping dropped frame
wrappers alive. The ledger excludes MetalFX private scratch, driver overhead
and caller-owned output. Track these separately in hardware measurements.

## Limits

MetalFX spatial support and scaler creation are checked on the device.
There is no temporal history, interpolation or display scheduling here.
The serial check in [the interaction lab](../development/interaction-lab.md)
is a transition and recovery test. Qualification still needs matched
moving-scene quality, native overlay and physical pacing, pressure and
thermal measurements on each pinned profile under #130, #5 and #93.
