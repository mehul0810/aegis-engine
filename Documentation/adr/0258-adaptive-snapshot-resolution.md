# ADR 0258 — Adapt one snapshot view before tone mapping

## Decision

For #130, let a game opt into `AegisMetal.AdaptiveSceneResolution` with
its HDR `SceneSnapshotRenderer`, shared residency ledger and a positive
GPU budget in milliseconds. The game owns the sRGB output and the frame.
Call `encode` with one snapshot and view, encode native overlays, then
submit. Abandon a failed frame. Use one instance per view on one render
thread. Existing initializers allow one frame at a time. The existing direct
and temporal renderers are unchanged.

The output must be a single-sample BGRA8 sRGB render target, at most
4096 pixels per axis and 8,388,608 pixels total. The existing
`AdaptiveResolution` policy uses completed command GPU intervals in
submission order. Keep unrelated GPU work and waits off that command.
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
For automatic scaling a denied spatial generation returns to native until
reset or resize. Exact 4K tier replacements follow the rule below.
The frame retains the selected generation through completion or abandonment.
The adapter observes submission resources without keeping dropped frame
wrappers alive. The ledger excludes MetalFX private scratch, driver overhead
and caller-owned output. Track these separately in hardware measurements.

## Optional overlapping submissions

Set `maximumFramesInFlight` to 1, 2 or 3. Match this to the renderer’s
available transform slots and the caller's memory allowance. Each generation
allocates a separate color, depth and, for spatial rendering, scaler and
resolve texture per slot. The whole generation must fit before switching.
A native allocation error preserves the last usable generation. Keep the
already allocated native generation as a fallback when no valid spatial
generation can be retained.

Submit each frame before encoding another. Supply distinct, nonaliasing
output textures for outstanding submissions. The adapter rejects reuse of
the same texture object, an unsubmitted predecessor or a full queue with
`busy` without waiting. It cannot detect overlapping backing allocations
through different texture views. Keep outputs alive through their last use.

No available completion leaves the current scale unchanged. A completed
command without usable timing breaks the streak. A decision reports the
last interval considered or nil when none is available. After a scale
change, resize or camera cut, discard outstanding old timings while the
submissions retain their resources. Each interval can affect at most one
successful decision. The adapter does not require the caller to keep a
submitted frame wrapper alive.

## Limits

MetalFX spatial support and scaler creation are checked on the device.
There is no temporal history, interpolation or display scheduling here.
The serial check in [the interaction lab](../development/interaction-lab.md)
is a transition and recovery test. Qualification still needs matched
moving-scene quality, native overlay and physical pacing, pressure and
thermal measurements on each pinned profile under #130, #5 and #93.

## Native host opt-in

Use the `NativeSceneSnapshotApp.runReportingStartupFailure` overload taking
a `NativeAdaptiveScene` for one window session. Supply the renderer budget
and a single shared ledger for the HDR renderer and its private attachments.
This path replaces scheduled SDR graph targets for that session. The
existing host overloads still use the graph and its heap limits.

The driver checks admission and stages the mandatory native generation
before invoking the game provider. An invalid drawable or denied generation
produces a redacted allocation receipt and uses the existing resize retry
interval. Returning to a supported size can resume rendering. A skipped
snapshot releases staging. A denied optional spatial generation can still
submit native output. The drawable dimensions set the camera aspect and
output resolution. The AppKit overlay remains a separate native view.
Both render paths use the authored horizon when requested.

Change `spatialEnabled` or `allowIncrease` in the provider. Call
`resetFeedback()` on camera discontinuities. A skipped provider result
keeps that request pending. The host publishes `lastSubmission` only after
the command was committed. This describes a submission, never a completed
or presented frame. Keep one controls instance per session. The provider
still owns its simulation clock and how to handle elapsed time after skips.

## Opt-in reconstructed 4K tiers

The physical v2 capture contract has two internal sizes. The automatic
75% step at 3840×2160 fits neither. Keep existing initializers unchanged
and share tier dimensions and structural bounds with the collector.
Use only the selected starting tier at first admission. Four consecutive
over-budget GPU samples allow reduction to 1920×1080. Thirty consecutive
samples below 45% of budget with increases permitted allow restoration
to 2560×1440 (80% headroom threshold adjusted by the pixel ratio).
Require five seconds of monotonic decision time per tier and at most
36 changes per uninterrupted sequence. A camera cut clears sample streaks
and preserves the current tier, dwell and count. Replace scaler resources
after abandonment because their previous command may never finish.

An unsupported output size, disabled scaling or unavailable MetalFX
reports native dimensions and unavailable mode. On the same 4K output,
re-enabling scaling resumes the last admitted tier with a fresh dwell and
timing streak. It preserves the switch count so a temporary disable cannot
bypass pressure or transition limits. When the first spatial
allocation or recreation of invalid scalers fails, hold native with
denied mode until resize or explicit reset.

If a replacement fails while the current 4K tier is still usable, keep
its complete generation and render at the same spatial size. Falling
back to native here would raise pixel work under pressure. Record the
requested size in `Decision.rejectedReplacement` for that draw. Discard
pending feedback from before the denial and require another five-second
dwell plus a fresh timing streak. Only successful changes count toward
the switch limit. Never retain abandoned or invalidated scalers.

Both native fallback and a rejected replacement interrupt measured
reconstructed evidence. A new sequence cannot repair an
invalid capture. The collector independently checks its own recorded
times and limits. Neither a submitted decision nor a completed command
establishes that the display presented a frame.

## Timing a reconstructed snapshot route

For #130 and #93, use the existing v2 collector, admission gate and Metal
bridge. The snapshot host reserves the render and its presentation token
before calling present. The drawable handler supplies presentedTime. The
command completion handler supplies this command's GPU interval and the
callback's monotonic route time. The policy's previous GPU sample belongs
to a different command. Never copy it into the current frame.

Register GPU completion after the snapshot frame commits. Registration
remains open across submission so finalization cannot seal a half-installed
observation. A rejected submission settles both reservations and remains
a drop. Diagnostics admission cannot veto rendering. Missing or zero
presented times remain missing. Offscreen draws have no drawable and
produce no presentation requests.

## Paired visual evidence

Make image capture a separate opt-in on the reconstructed session. Before
submission the same command resolves the current HDR input and MetalFX
result through the view's existing tone map into two private-to-capture
shared textures. This avoids reading a framebuffer-only drawable. The
frame and capture retain the staging lease through GPU retirement and
closeout respectively. Bound attempts to one per tier even on denial.

Only the asynchronous finalizer after callback drain can export a pair.
It requires the committed frame, successful GPU interval and exact
presentation token. Keep pixel conversion, digesting and PNG encoding
off the submission and Metal callback threads. The caller owns the
resulting artifacts. See the [ledger contract](../development/physical-mac-frame-ledger.md)
for timing, memory and review limits.

## Exact-screen startup

The host can opt into a resource-pressure veto with `setPressureDecision`.
The decision must be fresh at each draw and indicate normal, complete
telemetry. Missing, stale, future and out-of-order updates block quality
increases. `clearPressureGate` restores the manual control. This decision
does not reserve resources or authorize a generation. The shared ledger
still enforces allocation limits. Callers must supply decisions from the
appropriate budget and refresh them on their own control path.

`startPressureSampling` optionally refreshes those decisions off the main
thread using a monitor for the same budget. It admits one read at a time.
Stopping closes the gate, cancels future reads and prevents restart until
an in-flight read returns. Late results are discarded. Manual gate changes
are ignored while sampling is active and are accepted after cancellation.
The caller owns the monitor and may stop it independently. Host shutdown
stops sampling before draining frames.

A display mode alone cannot determine the drawable size of a resizable
window. For an exact 4K route, construct `NativeReconstructedDisplay`
with the rendering device and intended screen, pass it to the
`NativeAdaptiveScene` display initializer and use that same device in
`NativeSceneSnapshotApp.runReportingStartupFailure`. The existing
windowed initializers retain their sizing and activation behavior.

Use a borderless window in global screen coordinates with a local view
origin. Recheck the active mode, display identity, device registry ID,
backing geometry and configured drawable size after attaching the view
and on screen or geometry changes. A mismatch rejects startup or closes
the bound host. During the measured interval, losing key status or
drawing without focus or visible window status interrupts an attached
capture. Initial focus acquisition during warm-up is allowed. Keep
mode queries outside the frame loop. A matching window alone cannot
establish foreground visibility, actual presentation or hardware profile.
