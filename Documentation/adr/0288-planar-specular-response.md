# ADR 0288: Bounded specular lighting for one planar material

## Decision

For [#7](https://github.com/mehul0810/aegis-engine/issues/7) a scene can
supply one preintegrated `SceneSpecularResponse` on a `SceneRenderView`.
Use this opt-in path for a planar conductor under a known light field.
The caller owns capture selection, calibration, and freshness. The renderer
applies the response to **all** matching surfaces in that view. Use separate
views or omit the response when the same material needs two light fields.
An unchanged caller keeps its previous sky and lighting.

An arbitrary HDR integral per pixel would repeat expensive work. The
[product sampler](0287-bilinear-specular-sampling.md) passed three fixed
matrices before this integration. Here the offline benchmark computes 25
values for a specific plane and view range. Only the first Metal shift
supplies the runtime RGB grid. No quadrature sample or average over shifts
enters the scene. The remaining shifts and 16 cell centers are checks.

## Runtime contract

Each sample is linear outgoing RGB including Fresnel in [0, 32]. The 5×5
grid covers the two ratios of tangent and bitangent projections to the
normal projection of the direction toward the eye. The bitangent is the
normal crossed with the tangent. Store the tangent coordinate fastest.
The initializer rejects nonunit or nonorthogonal axes, a half extent below
0.001, grid bounds beyond ±4, invalid linear base color, roughness outside
[0.05, 1], wrong length and nonfinite values.

The opaque snapshot shader interpolates only at full metalness, a matching
world normal, base color and effective roughness (absolute tolerance
0.00001), and a normal-to-view cosine above 0.1. It fades to ordinary
lighting over the outer quarter of either half extent. Missing and
mismatched responses leave the previous path available. The table
replaces the metal environment contribution before occlusion and direct
lighting. Diffuse surfaces keep their own SH and sky. The view carries
the table through origin changes and probe selection. A changed response
invalidates temporal history.

A response uses 480 coefficient bytes, no new texture and no additional
dispatch on a frame. See the [snapshot ABI](0132-snapshot-metal-library-artifact.md#abi-22-planar-specular-response).
The 1,332-byte lab input has three records, each 25 RGB float triples and
nine diffuse float4 rows, little endian. It is a fixed test interchange.
Use the public initializer to supply a grid to another scene.

## Reproduce

From the repository root on a Metal Mac with Python 3.11 or newer, use a
new output directory.

```sh
swift build -c release -j 2 --only-use-versions-from-resolved-file
python3 -B Scripts/test-ibl-hdr-storefront.py \
  .build/release/aegis-benchmark .build/release/aegis-demo \
  --evidence "$TMPDIR/aegis-storefront-$(uuidgen)"
```

The wrapper first checks `--ibl-hdr-storefront-report` against the frozen
fixture hashes, directions, shifted estimates, diffuse coefficients,
independent quadrature, timings and working set. Then it uses
`--snapshot-weather-check --specular FILE SHA256` on that device. The
output contains both lighting inputs, numerical and scene reports,
comparison metrics and six PNGs each for the measured and oracle grids.
The native check uses the source shader. The optional packaged library
has a separate parity test.

## Frozen workload

Use the original AEGIS weather storefront, a dry 408 × 132 mm brass face
on a cabinet at (−0.29, 0.71, −4.504) m and its dark mounting plate. The
face has normal +Z, tangent +X, linear base color (0.8, 0.5, 0.2) and
roughness 0.35. Sample the city dusk map, its equal linear mix with the
gallery panels, then the gallery alone. Pair the diffuse coefficients
from each map with that map’s specular samples. Keep the same geometry,
lights and exposure within each pair. At 960×540, fix eye height at 1.6 m,
pitch at −0.13 radians, vertical field at 1.0472 radians and Z at 4.3, −1
and −2.75 m. Use PBR Neutral SDR at zero stops, with a −1 stop control.

The directions project to a 560 × 200 mm area centered on the receiver.
Require all 25 nodes and 16 held-out cell centers at every camera for
all eight shifts at 1,024 samples per proposal. The two finest independent
midpoint quadratures must agree within the larger of 0.005 or 1% per
channel. Candidate error must stay within the larger of 0.01 or 3%.
Use the same timing and memory limits as ADR 0287.

Require 32 or more altered receiver pixels at two or more code values,
at most 1% full white among them and no changes outside the plate
with a two-pixel raster tolerance. Check nonnegative finite, opaque HDR
and validate at least 32 interior pixels against independent ray-plane
intersection and CPU interpolation in a separate isolated draw. Require
all three paired SDR views to repeat exactly after a failed replacement
and on the return path. Dry weather must remove wetness on the street
and leave the sheltered views unchanged. Removing the shelter mask,
local lights, diffuse probe or light blockers, or lowering exposure,
must each affect pixels at each camera. At all cameras require a
separate effect from haze, bounce panels and sun with the roof removed.
Compare sun on and off with both roof slabs present. Require the street
to change and both sheltered views to match exactly. Every inset metal
pixel and a 3×3 oak patch under it must stay identical under the roof.
The same oak patch must respond to direct light when uncovered. Removing
glazing or local light reflection extents must affect the exterior and
leave both sheltered views alone. The near view looks through the opening.
The interior camera faces away from the panes. Only exposed water uses
the panel shape.

The first lighting control incorrectly expected a direct sun contribution
in the sheltered interior. The view frustum ends on the wall at Z = −5 m.
Its highest ray reaches about 2.54 m there, below the ceiling. Repeating
sun on and off without the roof verified the positive response at the same
camera. An initial single proxy also stopped 100 mm short of the wall. At
the threshold it admitted light across 21,120 pixels on rows 37–58. The
two blockers now use the ceiling and canopy dimensions from the fixture
itself. All three covered oak patches stayed identical. Removing the
blockers restored the directional response at every view.

For each method run a separate 454-frame process. There are 27 SDR
captures, nine HDR checks, 36 warm-ups, 360 timed frames, six reverse
checks, one valid reload and 15 optical controls. In the second process
only the specular nodes change. Render the finest independent integral
at the same grid nodes, with the same diffuse data and interpolation.
This tests the sampling method in the scene. The cell-center test
separately checks interpolation.

Use `compare-route-png.swift` to match all decoded BGRA digests to their
readbacks. Require exact sky controls and full-frame mean 8×8 block
SSIM of at least 0.9999 on each filtered pair. Sum absolute SDR code error
over the whole frame and divide by three times the number of visibly
changed receiver pixels. Require at most one code per channel on this
measure. A small receiver gets a proportionally smaller error allowance.

At each view warm six pairs and time 60 alternating pairs. Measure CPU
from snapshot creation through commit and GPU from command start to end
including SDR resolve. Exclude readback, image export and offline grid
preparation. Require nearest-rank p95 below 5 ms CPU and 33.34 ms GPU
on the test device. The residency ledger must stay within 256 MiB, process
high-water within 512 MiB and live leases return to zero.

## Local release measurements

Apple M1 Max, 32 GB, macOS 27.0.1 (26A434), Swift 6.4. Offscreen only. The previous sky, selected shift and independently integrated nodes use the same tone map. Open each 960×540 capture at original size to inspect the cabinet insert
below center, left of the handle. The distant plate is dark against the
wood. It reflects a much brighter, nearly uniform peach highlight at the
two closer views. The measured and reference versions look alike at
these scales. This intentionally simple room tests material response
under warm interior lighting and wet paving outdoors.

| View | Previous sky | Measured shift | Integral nodes |
| --- | ---: | ---: | ---: |
| street | ![street sky](../development/specular/street-sky.png) | ![street filtered](../development/specular/street-filtered.png) | ![street reference](../development/specular/street-reference.png) |
| threshold | ![threshold sky](../development/specular/threshold-sky.png) | ![threshold filtered](../development/specular/threshold-filtered.png) | ![threshold reference](../development/specular/threshold-reference.png) |
| inside | ![inside sky](../development/specular/inside-sky.png) | ![inside filtered](../development/specular/inside-filtered.png) | ![inside reference](../development/specular/inside-reference.png) |

### Offline estimates

All 600 Metal node evaluations and 384 cell-center interpolations passed. Node and center columns show the largest fraction of the linear error limit used by a single channel. Times in milliseconds are maxima across the profiled sample counts. Dense dispatch repeats 25 directions at 320×180. Sparse dispatch emits one value per direction at 1,024 per proposal. Cold preparation includes CPU and upload work. Bytes are the maximum workspace allowance.

| View | Node | Center | Dense | Sparse | Submit | Cold | Directions | Upload | Bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| street | 11.225% | 4.766% | 13.720 | 3.725 | 0.049 | 79.076 | 10.449 | 0.232 | 6672288 |
| threshold | 14.523% | 6.035% | 10.386 | 2.335 | 0.038 | 32.133 | 10.444 | 0.155 | 6672288 |
| inside | 14.442% | 7.891% | 16.925 | 4.764 | 0.057 | 29.778 | 10.392 | 0.152 | 6672288 |

One independent repeat rejected the gallery during offline calibration.
The initial guard combined two limits, so the log cannot identify whether
GPU work or CPU submission exceeded its budget. It published no grid or
images. The check now reports both times on failure. A separate repeat
with the same release binaries, inputs and limits passed. Its worst dense
GPU command took 18.615 ms, worst sparse command 2.423 ms and longest
submission 0.057 ms. It reproduced the measured grid byte for byte.
Treat the timings as observations on this device. Keep the previous sky
when a calibration fails.

### Scene comparisons

The changed count and peak code difference compare filtered lighting with the previous sky. No receiver pixel reached full white in all three channels. Linear error compares isolated HDR against the ray-plane interpolation. SDR codes and SSIM compare the integrated sampling result with independently integrated grid nodes.

| Camera | Changed | Peak code Δ | Linear pixels | Linear error | Error / limit | SDR codes | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| street | 147 | 16 | 95 | 0.0001190 | 1.190% | 0.02494 | 0.99999999 |
| threshold | 896 | 102 | 766 | 0.0039134 | 3.174% | 0.00595 | 0.99999994 |
| inside | 3238 | 92 | 3019 | 0.0038438 | 2.681% | 0.02193 | 0.99999914 |

Counts below cover the **whole frame**. The exposed control removes the shelter mask. The blocker control removes both roof slabs from the visibility test. The panel control keeps the emitter and removes its reflection extent. Sun and open sun isolate directional light with and without the roof. Open oak counts affected pixels out of nine.

| Camera | Wet | Exposed | Local | Blockers | SH | −1 EV | Sun |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| street | 173678 | 180545 | 489861 | 319835 | 494231 | 518400 | 290961 |
| threshold | 0 | 152140 | 518365 | 518400 | 510690 | 518400 | 0 |
| inside | 0 | 29276 | 515047 | 518400 | 514249 | 518400 | 0 |

| Camera | Haze | Bounce | Glass | Panel | Open sun | Open oak |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| street | 518400 | 159802 | 44245 | 118211 | 457576 | 9 |
| threshold | 518400 | 51402 | 0 | 0 | 461025 | 9 |
| inside | 516410 | 5317 | 0 | 0 | 464525 | 9 |

### Paired frame costs

Milliseconds from the measured-shift process. Wall time includes completion. All 454 frames completed. After an invalid replacement changed an early sample and corrupted the final SH row, all three original lighting records remained intact. The reverse camera sequence and a valid reload reproduced the original SDR bytes.

| View | CPU p50 / p95 / p99 | GPU p50 / p95 / p99 | Wall p50 / p95 / p99 |
| --- | ---: | ---: | ---: |
| street sky | 0.0693 / 0.1107 / 0.1265 | 1.2396 / 5.6597 / 6.2404 | 1.6949 / 6.0320 / 6.7065 |
| street filtered | 0.0651 / 0.1122 / 0.1528 | 1.1466 / 3.1118 / 5.6949 | 1.5206 / 3.4825 / 6.0413 |
| threshold sky | 0.0558 / 0.0940 / 0.1253 | 1.6250 / 3.4612 / 3.8764 | 1.9427 / 3.7758 / 4.2178 |
| threshold filtered | 0.0572 / 0.0880 / 0.1285 | 1.6475 / 4.6045 / 5.1409 | 1.9750 / 4.9833 / 5.5898 |
| inside sky | 0.0687 / 0.1067 / 0.1286 | 1.0228 / 3.3560 / 5.6084 | 1.3473 / 3.8413 / 5.9690 |
| inside filtered | 0.0685 / 0.1085 / 0.1373 | 0.8971 / 3.2057 / 5.1119 | 1.2778 / 3.7084 / 5.3999 |

Peak ledger charges were 133962548 logical bytes and 142983988 estimated bytes. Staging peaked at 703404 estimated bytes. All leases drained. Process high-water was 89456640 bytes. Sampled Metal allocation peaked at 42205184 bytes. These counters overlap and are reported separately.

## Identities and limits

The checked release was built from the source changes here on top of
`8cb67403444732427fff18d035a2d2442875b57e`. The source shader and
calibration hashes identify the measurements. The two clean offline
library builds agreed on all 1,779,356 bytes.

- Street.metal SHA-256 `6bd4f0f636c49005005938fa1337415a08473f7a81f224a05923c9c82a6f1e7f`
- Optional ABI 22 metallib SHA-256 `90d136322990ae254aa3bd0cb9d9cc61d9a60ba927d0c298e3c63c3f1a9fa939`
- Measured lighting SHA-256 `d49af93cd7fd36a934b131749f73496da1ccaa35e441f4259252447179d65dd1`
- Reference lighting SHA-256 `f0e7d5e394d0d85b583792d4eaf9276abfe4db77df28460f893d58730156028c`

The fixtures are synthetic. This covers a single planar material at three fixed views. Arbitrary HDR maps, curved materials, probe residency and blending, full GPU proposal generation, continuous camera motion, interactive display and independent game qualification remain open. Existing capability levels are unchanged.
