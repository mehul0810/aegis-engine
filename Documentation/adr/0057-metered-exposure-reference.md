# ADR 0057: Meter HDR luminance and adapt in stops

## Decision

Sample at most 16 × 16 cell centers from the linear HDR image. Estimate
luminance with the Rec.709 coefficients. Clamp negative channels to zero,
discard nonfinite samples, and use the lower median when a strict majority
of samples is usable. An all-black median leaves exposure unchanged. This
bounds sampling and avoids letting a small set of bright pixels set exposure.
[ITU-R BT.709](https://www.itu.int/rec/R-REC-BT.709/en).

The reference uses one 1 KiB shared Metal buffer per meter and consumes
results only after command completion. Feed the result to the Core
controller, which targets 0.18 scene-linear luminance by default. Calculate
the target in log₂ stops with separate brighten and darken rates. Clamp
stops to −8 through +8 and elapsed input to 100 ms. Reset restores the
initial setting. A frame binds the current exposure when encoding the
neutral resolve, then uses its completed measurement for the next frame.

## Verification and scope

`aegis-benchmark --exposure-meter-check` runs the actual Metal meter and
neutral resolve across dim, black and bright fields. The scalar controller
and physical Metal tests check the adaptation slope, invalid input,
Rec.709 coefficients, coverage and reset. Manual exposure and the native
and legacy defaults retain their existing behavior.

## Opt-in native path

`aegis-demo --auto-exposure` uses PBR Neutral and reads the last completed
meter result. It skips new sampling while a reading is in flight, leaving
the normal render queue and frame slots independent. A discarded command
releases its meter reservation. Resizing, restarting and toggling the
street driving camera reset the exposure and ignore old readings. Manual
exposure and the legacy HDR resolve remain independent options.

The median is a uniform-grid reference. Representative moving scenes,
spatial weighting, automatic and manual transitions during play, and
sustained presentation require separate validation.

`aegis-demo --exposure-transition-check` verifies the native pass on a
matched camera traverse between synthetic dark and bright walls. It
compares steady output, per-step exposure limits and reset pixels against
the same camera path with fixed exposure. The first adjustment only
counts time after a sample has been encoded. This avoids an oversized
step when callers supply elapsed time on the initial frame.

## Stratified sampling in the native opt-in

The fixed 16 × 16 cell centers can all hit the same part of periodic bright
geometry. The opt-in native meter now uses a grid up to 32 × 32 with a
deterministic per-cell offset. On images at least 128 pixels wide and tall,
each offset selects one of four positions per axis inside its cell. Smaller
images use centered sampling with their grid clipped to the image size.
The sample pattern remains fixed across frames. Median policy, invalid
coverage, rate limits, reset behavior, and exposure latency are inherited
from the original path. The shared per-meter buffer increases from 1 KiB
to 4 KiB and never grows with drawable size.

Run `aegis-benchmark --exposure-sampling-check` on Metal. Compare both
centered grids and the stratified one against the full pixel histogram
of the authored HDR patterns. Check two grille pitches, oblique windows,
uniform gray and black. The reported exposure target is the one
derived from the median before the controller applies temporal limits.
The matched CPU/GPU timing loop excludes fixture generation and queue
waiting on the CPU. It includes the GPU meter-only command and the CPU
collection and lower-median operation as separate measurements.

In the M1 Max release check, each centered grid showed a five-stop false
target swing at its matching grille pitch. The stratified readings matched
the reference at 1279 × 719, 1280 × 720, 1920 × 1080, and 3840 × 2160 for
all tested shifts. At 3840 × 2160, median GPU meter command time was
0.0065 ms centered and 0.0070 ms stratified. CPU collection medians were
0.0050 ms and 0.0158 ms respectively. These are isolated timings. The
native two-wall test retained the fixed-to-adapted steady-code comparison,
bounded brighten and darken changes, and byte-identical reset.
Real lighting calibration, metering for near-even mixtures and sustained
visible results require representative content.
