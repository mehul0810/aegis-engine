# ADR 0016: offscreen MetalFX temporal pilot

**Status:** private benchmark-only research. This does not integrate MetalFX into the native host, change the public renderer, define general actor identity, or establish production temporal reconstruction. It requires a supported MetalFX temporal scaler and the reactive-mask API (macOS 14.4 or later). The physical run below used an M1 Max on macOS 27.0.1, without a displayed window.

**Problem and alternatives:** Camera-only motion does not describe a moving vehicle, and a zero placeholder is not evidence of a usable temporal input. An unguarded reactive mask alone also did not provide a demonstrated current-frame output at the tested reveal. The pilot combines the existing static diagnostic with the separate fixed-car reference, and compares raw MetalFX output, a current-only bilinear control, and a conservative current-only fallback. A general entity-ID system and native/game integration are deferred until their lifetime and synchronization contracts are designed. A global scaler reset on every unsupported pixel was rejected for this experiment because unsupported background and actor pixels occur in most frames; it would continually discard all history.

**Input contract:** The fixed synthetic street includes a public 64×64 checker material and the eleven-part lab car. The actual renderer produces linear RGBA16Float color and ordinary depth32Float, with depth clear 1 and `isDepthReversed=false`. The serial static and fixed-car passes use the same camera, raster shift and scene frame. Car part/face identity takes precedence where present; otherwise the static diagnostic supplies motion. Finite projected vectors use previous minus current in input pixels with X right and Y down, and scaler vector scales are both 1. Missing/unsupported projection or a vector outside the finite half-float range uses a zero vector with reactive value 1. A projected vector whose sampled prior identity/depth test fails is retained with reactive value 1; sampled eligible pixels use reactive value 0. This eligibility remains a conservative diagnostic, not proof of color, lighting, material, transparent, skinned or unsampled visibility history.

The engine's raster matrices include jitter. The pilot subtracts `(previous raster shift - current raster shift)` from each projected vector before conversion to RG16Float. It uses the scaler's default unjittered-vector mode and does not also enable internal jitter subtraction. The scaler offset equals the engine's raster shift: the latter moves rendered geometry opposite the sample's displacement, matching Apple's offset-to-reference convention. A Halton (2,3) sequence provides 32 subpixel shifts. See Apple's [temporal upscaling discussion](https://developer.apple.com/videos/play/wwdc2022/10103/), [motion scale](https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerbase/motionvectorscalex), [jittered-vector option](https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerdescriptor/isjitteredmotionvectorsenabled), and [reactive-mask documentation](https://developer.apple.com/documentation/metalfx/mtlfxtemporalscalerbase/reactivemasktexture).

A separate post-pass inspects a 4×4 input reactive footprint for each output pixel. If any sample is flagged, it copies jitter-aligned bilinear color from the current frame; otherwise it copies the raw MetalFX output. This guarantees the guarded output selected in that post-pass is current-only where the footprint is flagged. It cannot detect a wrongly eligible input, and it does not replace or feed the guarded result back into MetalFX's private history; a later frame may still encounter history generated internally by the raw scaler. Boundaries and fine detail can soften, and this fallback is an experimental diagnostic, not a general temporal-safety solution.

**Validation and limitations:** `aegis-benchmark --metalfx-pilot` encodes a real 640×360 → 1280×720 sequence and creates a separate 384×216 → 768×432 scaler for the resize control. A CPU oracle reconstructs static world positions from actual depth and camera matrices and checks the car's previous part transforms; it also verifies mask classification, the exact half-float conversion, the 4×4 output footprint and selected output bytes. Stationary jitter changes left 220,621 static and 6,516 car vectors within 0.00196 pixels of zero. Combined movement checked 4,650 static and 6,427 car projections with maximum errors of 0.0043 and 0.0028 pixels. A deliberately large car displacement reached 0.0625 pixels of RG16Float rounding around a 154-pixel vector. A nonfinite jitter is rejected before submission.

In the reveal, 7,162 previously car-covered input pixels requested full reactivity. Comparing raw MetalFX with a freshly reset scaler using **identical** current color, depth, motion, reactive mask and jitter gave linear RGB RMS 0.006908 and maximum component difference 0.137695 over the 28,648 output pixels grouped under those input pixels. This regional comparison does not reveal MetalFX's internal sampling or prove the cause of the difference. The guarded output copied the current-only bilinear control for all of those mapped pixels. The full 4×4 dilation selected current-only color for 255,980 of 921,600 output pixels in that reveal and 234,512 in the last quality frame. Cuts and the recreated scaler matched a fresh scaler's RGB bytes on the same inputs. Unsupported geometry and background request reactive fallback; there is no general dynamic-actor solution.

A 32-frame moving synthetic sequence compared seven frames against an unjittered 1280×720 render of the same scene and material. The manifest retains all seven measurements and the raw output for the final measured frame. Across 6,451,200 output samples, linear RGB RMS was 0.050296 for bilinear, 0.046676 for raw MetalFX and 0.046393 for the guarded result. The native render uses the same implicit texture-sampling policy at a different resolution, so derivatives and mip choices can differ; it is a comparison reference, not converged ground truth. A stationary negative control with identical inputs but inverted scaler jitter offsets produced 0.083803 raw MetalFX RMS versus 0.043901 with the selected sign. These fixture-specific numbers do not establish general visual quality, motion stability, production readiness, or presentation performance.

**Resources and review triggers:** At 640×360 input and 1280×720 output, the pilot's fixed application-owned harness, masks, outputs and readback buffers account for 76,538,880 logical bytes; the separately rendered native control accounts for 79,257,600, and a fresh-scaler output/readback temporarily adds 14,745,600. Two pilot harnesses and the native control coexist during the sign test. These numbers exclude MetalFX's opaque internal allocations, scene resources, CPU `Data` copies and driver overhead. Dimensions and application-owned estimates are checked before allocation; retained synthetic evidence is capped at 256 MiB and existing output names are never overwritten.

On the stated device, a short release run with 10 warmup and 60 measured serial frames reported MetalFX-only GPU p50/p95 of 1.0334/1.4979 ms and the current-only fallback pass 0.1166/0.1740 ms. Main render plus static diagnostic, fixed-car pass, and combine plus bilinear are measured separately; these timings include no visible presentation or thermal study. Revisit an actual consumer only after defining stable actor generations and synchronized transforms, handling all moving/deforming/transparent geometry and material/exposure changes, investigating raw reactive behavior and subsequent internal history, validating upscaling against suitable references and motion sequences, and measuring representative visible performance. The original raw reveal and guarded evidence should remain available to assess those decisions.


## Explicit mixed-scene inputs

Run `aegis-benchmark --mixed-metalfx-reference` to feed the newer explicit scene's real color, depth, and packed mixed vectors into MetalFX. The serial sequence maps a 640 × 360 linear HDR input to 1280 × 720. The bridge verifies previous-minus-current vectors in input pixels after removing the raster jitter delta once. The scaler receives jitter separately and uses ordinary depth. Unsupported, unmatched, and newly revealed samples are reactive. The application textures and readbacks total 46,126,080 logical bytes before alignment, opaque scaler allocation, and scene resources. [Apple MetalFX temporal guidance](https://developer.apple.com/videos/play/wwdc2022/10103/).

On the M1 Max stationary control, 196,157 samples passed the input history check and the maximum unjittered residual was 0.00236 input pixels. The CPU bridge comparison covered every vector and reactive mask value. After the foreground actor moved, all 10,181 identified wall reveals were reactive. The first frame and camera cut matched the identical-input reset output. Raw output versus reset still differed at the revealed locations, with RGB RMS values of 0.006869, 0.004907, 0.019570, and 0.010736 across four frames. Those differences report history sensitivity. They do not certify ghosting, detail recovery, or improvement against a higher-resolution image reference. The mixed MetalFX path remains offscreen and disabled by default.

The release input-and-output readback sequence reported full-command median GPU time of 1.8264 ms across eight captures. The separate fixed-car pilot still passed. Its independently measured scaler time and quality metrics remain tied to its own workload.

### Mixed-scene reveal image quality

Run `aegis-benchmark --mixed-metalfx-quality` to compare raw temporal output, identical-input scaler reset, and jitter-aligned current-only bilinear at the same output wall samples over four consecutive frames. The two synthetic fixtures use a front-facing checker and an oblique asymmetric pattern. At reveal the actor moves away and the camera and geometry then stay fixed until the cut. The output reference averages the actual linear HDR renderer at 1280 × 720 over deterministic 4 × 4 and 8 × 8 subpixel grids; the reconstruction input remains 640 × 360. The native reference and low-resolution render share the texture-sampling policy, but derivatives at different render sizes can select different mips. The convergence comparison tests supersampling at output resolution only.

The gate requires 4 × 4 versus 8 × 8 RGB RMS within the larger of 0.001 and 10% of that frame's bilinear RMS, raw temporal RMS no worse than bilinear, and raw temporal RMS and peak RGB distance within the measured reference error of identical-input reset. A successfully measured rejection is printed in the report. Invalid inputs or failed motion/reset controls fail the command.

| Fixture | Wall samples | Reference convergence RMS / peak | Reveal RGB RMS bilinear / reset / temporal | Recovery +2 RGB RMS bilinear / reset / temporal | Full serial GPU p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Front | 10,181 | 0.003318 / 0.080447 | 0.022353 / 0.028017 / 0.028953 | 0.031049 / 0.033730 / 0.019907 | 1.8410 / 5.2912 ms |
| Oblique | 9,379 | 0.002489 / 0.081351 | 0.016719 / 0.021806 / 0.021710 | 0.023537 / 0.025900 / 0.018965 | 1.8592 / 6.3312 ms |

On M1 Max the input and reset controls passed. Raw temporal trailed bilinear at reveal and +1 and had lower RMS at +2 and +3 in both views. The reference convergence requirement rejected every comparison. The observed differences are specific to these fixtures and do not establish the cause of the error or prove general ghosting. Keep this path offscreen and establish a converged, footprint-matched reference before using this gate to qualify any change for interactive use.

The oracle reuses one RGBA16Float target and one depth32Float target (11,059,200 logical bytes total), and one rectangular readback capped at 7,372,800 bytes at 1280 × 720. It retains only bounded arrays for at most 65,536 selected samples per fixture. Reported command timings include the scaler and capture readbacks and exclude the separate reference renders and reset control. The two samplesets and timings do not establish native display cadence or sustained 4K performance.

## Issue #94 follow-up: matched output-space reference (2026-12-04)

This physical M1 Max run supersedes the earlier reference-invalid outcome above for these two fixtures only. It does not qualify MetalFX as a renderer feature: the unchanged reveal gate still rejects the temporal candidate in both fixtures, while retaining the raw temporal, identical-input reset, and current-only comparisons separately.

The low-resolution input is 640 × 360 and the output reference is 1280 × 720. Converged oracle draws pass the output/input ratio `(2, 2)` to `encodeBoxRasterReference`. `Street.metal` multiplies the implicit `dfdx(uv)` and `dfdy(uv)` vectors by the corresponding ratio and samples with the selected frontage's repeat, linear min/mag, linear mip, maximum-anisotropy-4 sampler. The GPU still selects and blends mip levels from those gradients; the reference does not force an LOD. A known-frequency cosine control agrees with its numerical mip control at the matched footprint (maximum error 0.000000); the deliberately wrong scale produces a 0.118530 peak difference. A second control sends a 1.0 m/tile checker through the actual `encodeBoxRasterReference` route at 256 × 144 output / 128 × 72 input: scale 2 versus scale 1 changes RGB RMS/peak by 0.057435/0.338555 for the front view and 0.026425/0.291670 for the oblique view. Empty or unchanged actual-path measurements make the reference unusable.

At each reference density `g`, the oracle renders the Cartesian grid of centered output-pixel shifts `((x + 0.5) / g - 0.5, (y + 0.5) / g - 0.5)` and averages its `g²` samples. The 4×4, 8×8, 16×16, and 32×32 comparisons reuse the same frozen output-space wall pixels. The reveal masks are 10,181 front samples (`f3d278b2e514a681`) and 9,379 oblique samples (`800ba9b18da5d384`), fingerprinted with FNV-1a. Input sequence, camera, checker generation, jitter sequence, and mask hashes are recorded in the evidence manifest.

| Fixture | 4→8 RMS / peak | 8→16 RMS / peak | 16→32 RMS / peak | Oracle generation | Logical temporary bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Front checker | 0.003318 / 0.080447 | 0.001425 / 0.040224 | 0.000727 / 0.017461 | 570.3 ms | 11.82 MiB |
| Oblique asymmetric | 0.002489 / 0.081351 | 0.001555 / 0.040340 | 0.000622 / 0.020375 | 538.0 ms | 11.75 MiB |

Successive RMS errors decrease, and the 16→32 RMS is within the frozen per-frame tolerance `max(0.001, 0.1 × current-only RGB RMS)` for all reveal frames. Runtime and reference costs are separate: the eight-command temporal/capture p50/p95 were 1.9656/6.0030 ms for the front view and 1.7368/4.3109 ms for the oblique view; the reference-generation costs above exclude those runtime timings. The evidence writer caps reveal samples at 32,768, rectangular readback at 7,372,800 bytes, reference renders at 1,378 per fixture, logical oracle storage at 32 MiB per fixture, and all written evidence at 96 MiB. It writes raw input/reset/temporal RGBA16F images, PPM previews, sparse reference previews, selected-pixel CSV samples, and `manifest.json`.

The separate actual-path footprint control processed 1,718 front and 1,577 oblique mask pixels. It took 3.4 and 3.5 ms respectively and reported 631,872 and 618,336 logical transient bytes; these costs are not included in the 570.3/538.0 ms reference-generation measurements above.

Measured host: Apple M1 Max, 32 GB, macOS 27.0.1, Xcode 27, Swift 6.4, and Metal toolchain 27.1. MetalFX temporal and spatial scaler support were both available. The base M1 8 GB tier was not available to this run; its feature status remains unmeasured. The manifest records the exact benchmark build revision. This offscreen experiment does not establish a displayed game route, production reconstruction, thermal behavior, or 4K frame pacing.

### Local reveal correction at 2x

[ADR 0290](0290-temporal-reveal-phases.md) adds a per-position assessment
alongside the combined reverse check below. The two commands answer
different questions. The local filter and its controls are unchanged.

Run `aegis-benchmark --mixed-metalfx-reveal` to test a separate output
resolve. The existing `--mixed-metalfx-quality` still evaluates the raw
scaler. Both commands use the same two fixtures, input bridge, reset and
jitter controls, reveal sample positions, converged reference and per-frame
RMS and peak gates. The new command reports raw errors as a control and
scores the corrected texture on every reveal frame. Raw evidence directory
exports remain exclusive to the original command.

The serial `HDRTemporalRevealPass` reads the current HDR source, temporal
output, motion, standard Metal depth and reactive mask on the same command.
Only marked pixels with at least five marked samples in their edge-clamped
3×3 neighborhood start a correction and populate the recovery history.
A previously supported pixel can still receive one recovery frame when
its current mask is clear or sparse. For a single depth layer at fresh
rejects reconstruct from the jitter-aligned source with
bilinear filtering and a bounded five-tap sharpening filter. Scale the
detail term by the larger of 4f(1−f) on the two axes, where f is the
fractional offset between adjacent input centers after jitter. An exact
center therefore preserves the sampled color. A half-step on either
axis applies the full filter to both axes. Clamp to the local channel
extrema. On the next frame reproject the previous mask with
unjittered motion and the previous raster shift. Its R8 integer texture
stores zero for unmarked pixels or a logarithmic depth bin for marked ones.
Matching within one bin allows a 50% temporal contribution on recovery
alone. On repeated rejection, reduce the 75% contribution by the product
of the interpolation factor above and a smoothstep from zero to half
an input pixel of motion. This keeps stationary and centered samples
unchanged while limiting stale color during interpolation. Stable pixels
and reset frames pass through unchanged. The temporal scaler retains its
own internal history. After an abandoned command discard the pass.

At a depth boundary, sharpening a bilinear point sample can amplify
the wrong layer. For an admitted rejection or recovery, inspect the
positive-weight taps of the output pixel. Keep the original correction
for invalid taps or depth span at most (1 − nearest depth)/64. No
neighboring mark alone can start a correction.

For a shallow step within one history bin of the nearest tap, prefer
the bounds of the positive bilinear taps if they themselves cross a
shallow step. This excludes unrelated layers that only touch the box.
Otherwise use the footprint bounds. Blend
the bilinear point sample with the scaler and clamp each channel to
the tap range. Use the depth variance under the bilinear weights to
distinguish interpolation across layers from an edge merely touching
the footprint. Divide by the maximum variance (depth span squared
over four) and clamp to [0,1]. The scaler weight ranges from half
at zero variance to one at maximum variance. Reduce this weight by
up to one eighth using the same motion and interpolation product.
Measure common drift by the distance from zero to the velocity bounds.
Opposing motions therefore retain the original weight along shared
zero components.

For a larger depth step, project the scaler's RGB onto the segment
between the bilinear point sample and its integral over the output
pixel. Use the point sample if the scaler disagrees with the direction
of change or the squared segment length is at most 1e−10. This limits
foreground bleed and keeps unrelated history colors out of the result.
Attenuate the projected change by `1 / sqrt(1 + spread² / 8)`, where
spread is the motion diagonal below. Eight is the squared diagonal
of the 3×3 sample centers. This reduces transfer even before the
three-pixel fade starts.

In both cases, fade the correction toward the point sample as motion
diverges. Measure the diagonal of the taps’ motion bounding box in
input pixels. Use a smoothstep from three pixels (the footprint's
maximum support width) to five (one more texel on each side). These
heuristics were developed on the moving slats. They require separate
testing with other trajectories, geometry and devices.

For each axis, measure the offset t from the nearest input texel center
after jitter. The half-texel output footprint gives the next texel weight
`max(t + 0.25, 0)² − max(t − 0.25, 0)²`. Reflect t for the previous
texel and assign the remainder to the center. Multiply axis weights
for at most nine clamped taps. At a center the weights are 1/16,
14/16 and 1/16. Halfway between centers each side contributes 1/2.
Keep the scaler's alpha. This estimates coverage from existing samples.
It cannot recover geometry missed by all input samples, and steep slopes
can trigger the depth heuristic. Run both moving edge layouts below
and the boarding comparison alongside the original two fixtures.

The history texture and separate RGBA16Float result add 33 logical bytes
per input pixel. The comparison also charges the additional output readback
against the existing 64 MiB texture and readback cap. Oracle allocations,
host analysis, scene resources and opaque MetalFX internals are separate.
No extra CPU wait is needed by the pass. The benchmark deliberately reads
back images and cannot measure presentation cadence.

These heuristics were developed on the two mixed fixtures. A coarse depth
match can conflate nearby layers or reject correspondence under camera
motion. Use the [boarding comparison](../development/interaction-lab.md#boarding-reveal-reference)
to check a second development scene and the existing fallback on
unsupported devices. No default renderer change or tier qualification
follows from the benchmark.

### Moving edge challenge

Run `aegis-benchmark --mixed-metalfx-motion` on macOS 14.4 or newer
with reactive temporal MetalFX. The oblique checker is behind nine vertical
slats 35, 55 and 75 mm wide on 190 mm centers. The camera translates
18 mm per tick. The slats move 55 mm per tick and reverse after tick 4.
The lab renders seven frames at 640×360 and reconstructs 1280×720.

For ticks 3 through 6, reproject current background inputs to the previous
jittered image and select locations previously covered by red slats. Require
over 100 history pairs and 101–32,768 reveals, each reactive with over
0.1 px horizontal motion after jitter removal. Freeze the odd/odd output
sample in each selected 2×2 block before comparing colors. This fixed phase
can sample an adjacent input under jitter. It deliberately includes edges
and partial coverage. It does not isolate wall shading or prove which
samples received correction.

Keep the analytic and actual wrong-footprint controls. For every tick
require decreasing RMS differences across 4, 8, 16 and 32 samples per
axis and a final RMS difference at most max(0.001, 10% of current-only
RMS error). Withhold scores when the reference fails. Compare the same
locations for bilinear, reset, raw and corrected results. Corrected RMS
must beat or tie bilinear. Corrected RMS and peak must each stay within
the respective reference uncertainty of reset. Any missing or failed
tick blocks a pass. Keep native rendering available independently of
these offscreen measurements.

#### Axis sampling control

The original Cartesian grid has only 32 distinct horizontal positions at
32×32. A vertical silhouette can cross a whole column of samples at once.
The original command and verdict remain available. Run the same scene with
`aegis-benchmark --mixed-metalfx-motion --stratified` to isolate this effect.

For an n×n layout subdivide each cell into n bins per axis. In cell
(x, y), take the center of subcell (y, n−1−x). The reference still uses
one render per cell. On each axis this visits every one of n² equal bins
at its midpoint. The worst possible area error for a single axis-aligned
half-plane is therefore 1/(2n²) before raster quantization. This bound
does not cover shaded pixels, corners, diagonal edges or GPU precision.
Check the cell and both axis distributions at all four densities and
require the regular grid to fail this distribution check.

Keep the same input-derived masks, 2× texture footprint, density sequence
and quality thresholds. At the finest density repeat the render with both
within-cell offsets reflected. Require the RMS disagreement to fit the
same convergence limit. This costs another 1,024 offscreen renders per
measured tick. It does not enlarge the candidate tolerance. The two
layouts share rasterization, textures and lighting. Agreement alone cannot
detect a common rendering error. Report the two commands separately.

For a phase check, append `--phase 0`, `--phase 1`, `--phase 2` or
`--phase 3` after `--stratified`. These select top left, top right,
bottom left and bottom right respectively. The default remains phase 3.
Each command uses one fixed phase for all ticks and reports its own
mask fingerprint, reference convergence, error and exit status. Compare
all four before making a claim about the full block. A passing phase
cannot compensate for a failure or withheld reference in another.

#### Reverse motion counterexample

Run `aegis-benchmark --mixed-metalfx-motion --stratified --reverse`
to reproduce the slower opposing trajectory found during #10 development.
The camera moves −12 mm per tick. The slat offset uses the original
triangle wave with a factor of −45 mm. Freeze the complete 2×2 output
block for each input reveal, in row-major order. Require 101–8,192 input
reveals to stay within the existing 32,768 output sample budget.
The combined masks for ticks 3 through 6 on the development M1 Max
were `a5d541ccf3cc60bd`, `d0a939c2f11f5695`, `69139f101a4e260d`
and `5ceaa203f46fc26d`.

Apply the original convergence, reflected reference, RMS and peak gates
to each combined mask, as in the initial counterexample. Report the
four constituent positions separately for diagnosis after convergence.
Their individual errors can exceed bilinear even when the combined
mask passes. This mode has no individual phase verdict. Keep all four
original forward phase checks separate. These two development paths
cannot establish quality for an unseen trajectory.
