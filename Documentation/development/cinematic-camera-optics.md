# Bounded cinematic camera optics reference

[#99](https://github.com/mehul0810/aegis-engine/issues/99) requires opt-in
motion blur and focus effects. The existing `TemporalHistoryContract` owns
view, extent, origin, cut and sampled-geometry validity; `SceneTemporalSample`
reports unjittered projected motion. `AegisMetal.CinematicCameraOptics`
consumes those contracts and evaluates bounded spatial optics on
CPU-authored current-frame scene-linear radiance. It provides a numeric
reference and small preview path rather than a production GPU pass.
No default camera, temporal reconstruction or display pipeline changes.

## Inputs and ordering

- Supply current-frame radiance, optional positive **linear** view distance
  in metres per pixel, optional current-frame surface identities, and the
  existing temporal frame keys. Do not pass Metal's normalized depth as
  metres. Nil depth, e.g. sky/unsupported transparent samples, bypasses the
  two spatial effects.
- Construct a compact motion field only for two successfully completed,
  consecutive frame sequences. Use `MotionField.vector` with the existing
  projected samples and sampled geometry eligibility decision for each
  supported surface. Invalid or newly revealed samples have nil vectors.
  The field must match both frame keys and their explicit sequence numbers;
  same-view stale motion from an earlier frame pair cannot authorize blur.
  Camera cuts, resize, rebase, skipped frames, changed scene and submission
  failure use the existing current-only frame decision. The current color
  buffer remains authoritative in every case.
- Configure shutter angle (0–360°, zero off), maximum motion length (1–16
  input pixels) and 2–17 taps. Use the actual current-to-previous unjittered
  input-pixel displacement, scaled by shutter angle/360 and capped in length.
  Sample nearest current-frame pixels along the trailing segment. Reduced
  motion bypasses this pass without disabling focus. A neighbor is admitted
  only if its current depth agrees within the authored absolute/metre and
  relative tolerances and its instance and topology generation match the
  center. No history color is sampled; missing or mismatched data stays sharp.
- Configure focus with focal length in mm (8–300), f-number (0.95–32), sensor
  width in mm (8–70), and a valid focus distance in metres beyond the focal
  plane. The thin-lens circle of confusion radius uses
  `f² / (N * (focus - f)) * |(depth - focus) / depth| * width / (2 * sensorWidth)`
  in consistent millimetre units. Clamp the radius to the configured 1–8
  input-pixel limit. Focus uses center plus eight radial taps per ring
  (one or two rings), current depth agreement, and independent on/off
  control. The game can advance focus-distance parameters each frame for a
  focus pull. A center at the focus plane remains sharp; depth gating avoids
  pulling a dissimilar-depth neighbor across its edge. This conservative
  sampled approximation does not model layered transparency or complete
  defocused foreground coverage.
- Run motion then focus; both consult the original current depth field.
  Results are unexposed scene-linear Rec.709 radiance suitable for the
  consumer's existing HDR source upload. Feed into the ordinary
  tone-mapping/display resolve (or the separately opt-in bounded look
  preparation under #102 once available); use the existing display/UI
  routing afterwards. Do not apply camera effects to the native HUD or text.

The reference uses at most 262,144 input pixels, each dimension at most
1,024, compact input arrays, up to 17 taps per pass, and an explicit logical
reservation for up to two additional RGB pixel arrays. No GPU readback or
hidden per-frame allocation on the ordinary renderer route is added.
`motionStatus` distinguishes disabled, reduced motion, unavailable history,
unavailable/mismatched field and sampled operation. Numeric counters report
centers admitting off-center contributions and maximum bounded footprints;
these are not timing or actual displayed blur measurements.
Invalid settings, dimensions, depth/radiance values or memory reservations
reject before output. Retain the validated base image or last accepted
configuration rather than using an invalid result.

The regression source includes shutter scaling, near/far focus plane,
depth/identity gate, invalid and stale fields, reduced motion, reset on cuts,
resize/rebase, skipped sequence and submission failure; it has not been
executed under the owner's waiver. A GPU implementation with reconstruction
ordering and transparent geometry is still required for sustained gameplay.
Freeze matched foreground/background, panning/actor, focus-pull, blur-length,
edge-bleed, comfort and memory/time budgets; compare visible near/far and
disabled controls on pinned independent consumers and physical displays.
Report pass bandwidth/tails and target lifetime before qualification.
No default-graphics or capability maturity claim follows from this reference.
