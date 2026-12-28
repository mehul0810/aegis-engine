# Generic snapshot weather and working-set evidence

This page records the original weather fixture. [Follow-up integration evidence](snapshot-recovery-evidence.md) covers a 2:1 terrain edge, exposure history, per-view light culling and resize recovery under pressure.

The tested implementation is `5956e24568181392a9f233f1a014609b305717a0`. The release checks ran on an Apple M1 Max with 32 GiB unified memory and macOS 27.0.1 (26A434). The active display reported 3456×2234 at 120 Hz. All rendering checks below used offscreen targets. The default renderer, macOS deployment floor and existing sample entry points remain available.

## What a consumer supplies

| Subsystem | Implemented behavior | Remaining production evidence |
| --- | --- | --- |
| Core | [Snapshots](../../Sources/Core/RenderSceneSnapshot.swift) select layer-visible lights per view in stable ID order and account for retained payload. | Representative simulation and submission costs, including rejection and recovery in an independently maintained game. |
| Platform | [The native host](../../Sources/Platform/NativeSceneSnapshotApp.swift) accepts a shared working set alongside its cadence policy. | Visible resize, close, relaunch and display changes on the declared host. |
| Memory | [Renderer and target leases](../adr/0154-generic-host-working-set.md) survive in-flight use, failed replacement and retained target handles. | Process and Metal high-water measurements under sustained real pressure, including other game resources and recovery. |
| Rendering | [Generic opaque passes](../adr/0157-snapshot-environment.md) share the same per-view inputs across supported material paths. | Presented image parity, frame delivery and GPU traffic for a pinned game scene. |
| Geometry | [Heightfield tiles](../adr/0155-heightfield-tiles.md) use matching halo samples for shared edge normals. Surface queries evaluate the rendered triangle planes. | Streaming, mixed-resolution joins, physics and navigation with representative data. |
| Lighting | Up to 32 unshadowed point or spot lights per view, with filtered layers and origin-relative positions. | Dense scenes, occlusion and local shadow quality, stability and cost. |
| Atmosphere | [A homogeneous atmosphere](../adr/0156-scene-atmosphere-reference.md) uses caller-controlled daylight and exposure. Independent rain and wetness inputs change haze and surfaces. | Authored outdoor-to-interior and day-to-night transitions. The lab has no precipitation, volumetric sky or local shelter simulation. |

## Reproduce the implementation checks

Run from the engine root on a Mac with Metal and the Metal toolchain.

```sh
AEGIS_TEST_NATIVE_PROBE=1 AEGIS_TEST_WARMED_LIFECYCLE=1 AEGIS_TEST_MEASURED_PRESSURE=1 swift test
swift build -c release
python3 Scripts/compile-metal-shaders.py
python3 Scripts/test-snapshot-metallib.py
python3 Scripts/test-demo-arguments.py .build/release/aegis-demo --with-metal --full-replay
.build/release/aegis-demo --adaptive-report
.build/release/aegis-benchmark --scene-environment-check
.build/release/aegis-benchmark --scene-snapshot-check
.build/release/aegis-benchmark 3840 2160 240
```

The Swift suites passed 745 tests. The CLI suite passed 20 tests with the full replay. Five Metal shader sources compiled. The warmed lifecycle test retired 64 commands over 32 measured sessions after four warmups. It ended with zero live tracked resources and zero reserved target bytes. The independent pressure replay completed a single cycle with zero leases left. Neither run induced real OS memory pressure.

The [working-set tests](../../Tests/Rendering/NativeSnapshotWorkingSetTests.swift) block a submitted frame on a shared event and drop its renderer. The charge persists until completion. They also check allocation denial, rollback, retry, retained textures, abandonment and session drain. Driver allocations and process footprint are outside the shared estimate.

## Pixel and timing controls

The [environment benchmark](../../Benchmarks/GPU/SceneEnvironmentReference.swift) uses one flat 16×16-cell tile at 320×180. Dry, point, spot, wet-only and storm controls produced distinct pixel buffers. The explicit neutral interior matched the dry control exactly. This short range stays inside the legacy fog onset. The renderer charged 17,088 planned bytes and the target heap 507,904 bytes. Both leases retired. [Linear HDR readback tests](../../Tests/Rendering/SceneEnvironmentTests.swift) separately exercise falloff, cone cutoff, masks, shifted origins and transmittance.

Each row uses five warmups and 30 serial samples. Times are milliseconds. CPU time covers frame creation through submission. The GPU interval excludes the separate pixel checks.

| Scenario | CPU p50 | CPU p95 | GPU p50 | GPU p95 | GPU p99 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Dry, no emitters | 0.0167 | 0.0203 | 0.0612 | 0.0729 | 0.0769 |
| One point | 0.0165 | 0.0199 | 0.0497 | 0.0534 | 0.0663 |
| Eight points | 0.0164 | 0.0205 | 0.0579 | 0.0881 | 0.0956 |
| 32 points | 0.0167 | 0.0191 | 0.1369 | 0.1435 | 0.1442 |
| One spot | 0.0165 | 0.0239 | 0.0364 | 0.0438 | 0.0453 |
| Storm, eight points | 0.0166 | 0.0191 | 0.0620 | 0.0654 | 0.0676 |

A disposable SwiftPM consumer resolved the exact local engine commit and used the [weather lab](../../Samples/NativeWindow/SnapshotLabScene.swift) builders. It rendered three instances with two local lights at 960×540 and copied BGRA8 sRGB pixels with the native host clear color. Source and verified ABI 4 bundled shader selections matched byte-for-byte. The 16-second cycle closed exactly. Each digest below covers uncompressed pixels.

| Elapsed seconds | SHA-256 |
| --- | --- |
| 0 and 16 | `6f0e9fb7ffcd060324fcb14fbcd3d63c3509438bae7da8e070788d7fe87989ab` |
| 4 and 12 | `02152e81f4ccde18944dc95761589c0455150e108da1ffdc807a379b49baa0da` |
| 8 | `a9330a95c4063bd3de66a8c9dd130157440fcabced0bbc08d0c90ca8df17cbd0` |

A separate game source snapshot built and passed its existing offscreen smoke route using a disposable dependency pin. The game used its existing street rendering path. The weather lab remains a synthetic fixture.

## Sustained weather check

The same temporary package used a single 3840×2160 BGRA8 sRGB target with depth. It sampled the weather lab at 60 simulation steps per second. Each iteration created the snapshot, encoded three instances and two local lights, submitted one Metal command and waited for completion. A monotonic timer paced submission. There was no drawable, image copy or readback in the timing loop.

The predeclared engineering checks required 3,600 warmup frames, 10,800 measured frames, a GPU and serial wall p95 at or below 16.667 ms, two stable leases throughout and no leases after teardown. The single run passed those checks. Timestamps covered approximately 60 to 240 seconds. Nearest-rank timings are in milliseconds.

| Interval | p50 | p95 | p99 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Snapshot creation through CPU submission | 0.193 | 0.540 | 1.426 | 9.558 |
| GPU command | 1.253 | 1.279 | 1.295 | 1.440 |
| Snapshot creation through completion | 2.254 | 3.600 | 5.831 | 17.083 |
| Start lateness relative to requested time | 3.987 | 6.551 | 7.646 | 13.145 |

One measured frame exceeded 16.667 ms through completion. One completion fell after the next requested start time. The ledger stayed at 67,948,164 bytes across the run, including 52,868 renderer bytes and a 67,895,296-byte target heap. Metal device allocation was 68,665,344 bytes at each of four minute checkpoints. These counters overlap. The ledger ended at zero and the OS reported nominal thermal state before and after. The raw CSV stayed local with SHA-256 `c0ac09a0968d684544240722ba76a49cf2f6a87ec51789095fd08a5670a6c20b`.

## Unchanged workload comparisons

The two-view 1280×720 benchmark used 10 warmups and 120 serial samples per size. At 1,024 instances, 512 visible per view, GPU p95 moved from 0.1170 ms on `619ba78` to 0.1176 ms. Serial wall p95 rose from 0.4984 to 1.0287 ms. Three additional runs of the new revision measured 1.0012, 0.4391 and 0.4620 ms. The tail varied enough to warrant a longer alternating comparison before attributing a change to the implementation.

On the separate 240-frame direct SDR street route at 3840×2160, GPU p95 measured 0.54 ms before and 0.46 ms after. Serial wall p95 measured 1.20 and 1.08 ms respectively. Both runs passed the walk, enter, drive and goal checks. Neither short comparison establishes a speedup or a display rate.

## Qualification boundary

The [Level 3 record](capability-qualification-v1.md) needs a frozen budget, independently pinned representative workload, per-tier physical evidence, failure and recovery results, and review. No subsystem promotion follows from these checks alone. The [physical capture contract](physical-mac-performance-capture.md) accepts a supported profile on the available device. Neither a specific older OS installation nor a different chip model is a prerequisite for work on the current device.

## Opt-in storefront rain exposure

Build with `swift build -c release`. For a windowless check, run

```sh
out="$(mktemp -d)"
AEGIS_STOREFRONT=1 AEGIS_WEATHER_EVIDENCE_DIR="$out" .build/release/aegis-demo --snapshot-weather-check
```

For a visible, repeating 16-second approach and return use
`AEGIS_STOREFRONT=1 .build/release/aegis-demo --snapshot-weather-lab`.
Omit the storefront variable to keep the original weather lab.

In a generic snapshot, opt in with `SceneAtmosphere.usesWetnessMask`.
A linear metallic-roughness map's alpha scales rain exposure before
substrate darkening, roughness changes and film lighting. A value of 0
shelters the material and 255 receives the full view wetness. Green and
blue retain their original meanings. Maps use the existing linear mip
chain and filtered sample. No additional shader lookup or texture slot
is required. See [snapshot ABI 8](../adr/0132-snapshot-metal-library-artifact.md).

This original sample uses three meshes, 13 opaque draws, 17 local lights (including nine shelf spots)
and a 16 MiB logical renderer limit. Its 960×540 checks compare clear,
storm without film, storm with film, uniform exposure and a night lighting
control. Compare the central 160 columns at rows 340–349 for shelter and
430–489 for exposed paving. The former must have zero red-channel changes
when toggling the film and more than 800 when disabling the mask. The
latter must change more than 1,000 red samples when toggling the film.
The sill, threshold and inside views hold storm lighting fixed. The
`sill.png` checkpoint at 44% approach shows the staggered exterior slabs,
sill and square terrazzo tiles. It must repeat exactly and differ from
both the street and closer threshold captures. The interior
must match with film disabled and the return must reproduce the original
storm view exactly.

The exposure map represents authored shelter and surface variation.
It does not simulate falling rain, runoff, local light occlusion or
reflections of scene geometry. The fixture is diagnostic art. Offscreen
readback does not qualify continuous gameplay or a physical display.

### Falling rain

The same storefront switch enables two extra night captures, `rain.png`
and `rainNext.png`, separated by a simulated 1/60 second. The non-rain
images isolate surface wetness from precipitation. At full intensity
the lab submits 2,048 streaks in one additional draw (15 total with glass), falling
four metres in half a second outside the awning. The shader clips against
opaque depth. The dry and interior controls must match exactly with and
without precipitation. Repeating a full fall must return identical pixels.

Supply one `SceneRainVolume` per snapshot and reserve `maximumRainStreaks`
in the renderer budget. The default is zero. A volume spans 0.5–128 metres
per axis in a game-selected world location. Each selected view must resolve
both corners inside its local coordinate budget. Up to 4,096 streaks use
the caller's phase, intensity and visibility mask. The GPU derives vertical or slanted
trails from deterministic seeds and caps length at 64 pixels. Each streak
is two triangles. An insufficient streak or draw budget fails before encoding.

This is a local visual effect with an authored shelter boundary. It does
not detect roofs, generate splashes, simulate wind or model scattering.

### Shelf contacts

`AxisAlignedDiffuseBlocker` measures the fraction of uniform diffuse light
blocked by one local axis-aligned box. Only faces visible from an exterior
point contribute. The existing rectangular cosine integral clips them to
the receiving hemisphere. Invalid normals and points on or inside the box
return nil.

The storefront bakes a 256×480 base-color atlas at setup. Each of nine
shelves checks five fixed parcels per texel in its 256×48 strip, including
padding. One extra strip covers the other faces. The strongest single
occluder is a lower bound on combined coverage. This approximation also
darkens direct diffuse color. It cannot track moved parcels or individual
lamps. The regression compares the three-face result with independent
numerical area integration to an absolute tolerance of 0.00003.

### Finite lamp highlights

Run the release demo with `AEGIS_STOREFRONT=1` and
`--snapshot-weather-check`. Set `AEGIS_WEATHER_EVIDENCE_DIR` to an empty
directory for matched 960×540 SDR frames. Compare `point.png` with
`night.png` at identical exposure. The only input change is the reflection
shape of three horizontal strips and two vertical sconces. The emitter
centers coincide with the visible luminous faces. The clear, disabled-film
and sheltered controls must stay unchanged.

A point light can opt into a two-sided `SceneLightPanel`. Each half-size
is 0.005–16 m and the half-diagonal must fit the light range. The reflected
view ray meets a world-aligned rectangle. A roughness-dependent edge
feather approximates the footprint. This replaces the point highlight
only on the water layer, retaining Fresnel response and squared range fade.
It does not integrate a full area-light BRDF, trace visibility or reflect
arbitrary surroundings. Direct substrate lighting still uses the center.

### Glazing, contact shading and drift

The fixed approach splits the building and trim by finish. Faces that face
away from both ends of this straight camera path are omitted. Other camera
paths and shadow passes would require full geometry. Three timber panels
use a setup-time atlas with eight-centimetre contact falloff around the
projected shelf and carton edges. The depth gap between each carton
and the backing reduces its contribution. This is static shading, with no visibility
queries for moving objects.

Opt into `SceneGlazing` with `allowsGlazing` and reserve one draw. One XY
sheet may have a full-height opening. Linear upper and lower radiance form
a gradient. Analytic lamp reflections use the selected panel lights.
Compare `unglazed.png` to `night.png`. At least 5,001 pixels must change
in rows 160–239 outside the central 240 columns, with no RGB changes
inside those columns. The renderer test separately checks a reflected
lamp aligned with the view and the transmitted opaque color at normal
incidence. No refraction, overlapping panes or general scene reflections
are supported.

Rain draws after glass. Keep the volume on the camera side of the sheet.
The storefront sets X/Z drift to (0.85, -0.18) metres per fall. A nonzero
drift varies droplet length, opacity and lateral displacement by seed.
Displacement per axis cannot exceed half the smaller of the horizontal
extent and fall height. The original uniform vertical path uses zero drift.

### Reflected color and moving-camera checks

The storefront adds nine `SceneBouncePanel` rectangles for the rear wall,
counter fronts and columns. The snapshot API accepts up to 12 game-selected
XY rectangles facing +Z. The renderer samples local point and spot lighting
at each center, multiplies by diffuse reflectance and divides by π. The
existing opening approximation transfers this light to PBR receivers.
The wet film also reflects these rectangles over the sky, with roughness
softening their edges. Directional light, arbitrary surfaces, occlusion
along the bounce and recursive lighting are outside this model. Avoid
overlapping proxies for the same source of diffuse energy.

Compare `direct.png` with `night.png` and `dryDirect.png` with `clear.png`.
All other inputs in each pair match. The renderer tests isolate indirect
red light and reflected sky loss using independent center-pixel calculations.
The close view also exercises two-segment front bevels on the shelf rims,
cabinetry, pulls and packages, a 256×384 wood map and 256×256 wrapping map.
Both have matching roughness maps and remain dry under the shelter.

The fixed storm camera advances twice by 14.1 mm from the sill. Each step
must change the mean absolute encoded RGB by 0.05 to 8 levels out of 255.
A deliberate jump to the threshold must exceed 8. Reverse travel and a
return after the jump must reproduce the same pixels. This detects gross
discontinuities and state leaks. It does not measure local shimmer,
reprojection, display timing or stability in a moving game.

## Opaque scene lighting and temporal reference

Use an empty output directory for the opt-in [triangle reference](../adr/0221-scene-trace.md).
This uses the native weather check offscreen. The regular storefront still
uses the raster path.

```sh
swift build -c release -j 2
out=$(mktemp -d)
AEGIS_STOREFRONT=1 AEGIS_TRACE_STOREFRONT=1 AEGIS_WEATHER_EVIDENCE_DIR="$out" \
  .build/release/aegis-demo --snapshot-weather-check
swift test -j 2 --filter SceneTrace
```

The 480×270 fixture retains hidden faces, removes baked shelf contact
occlusion and uses the existing point and spot sources without reflection
or bounce panels. All nine SDR exports share the same display transform.
Compare direct against diffuse-only and reflection-only additions, then
compare raw, spatially filtered and temporally accumulated light. The
remaining frames sample motion, night relighting and the shelf close-up.

Both isolated contributions must change mean absolute linear RGB by
more than 0.001. The 5×5 spatial pass filters incident diffuse light on
the same triangle before applying textured albedo. It avoids smoothing
metallic and smooth reflections. The filtered sample must reduce error
against the filtered accumulation by over 20% versus raw. This measures
agreement with that estimator, not error against ground truth.

The check verifies a two-sample mean, more than half the pixels reaching
32 samples and over 90% lower adjacent-frame change at rest. A 12-step
jittered approach exercises reprojection. Eye translation limits retained
history to four samples. A cut and return from night must both reproduce
the original single sample exactly. Separate Metal tests cover an emitter
behind the camera, removal and recovery, a revealed background, a mixed
metal/diffuse texture edge, invalid jitter and skipped frames. These checks
do not measure physical presentation or establish a production quality tier.

## 1080p reconstruction and secondary visibility

Run the [extended reference](../adr/0222-trace-reconstruction.md) in a fresh
directory. It uses the same native sample offscreen.

```sh
swift build -c release -j 2
out=$(mktemp -d)
AEGIS_STOREFRONT=1 AEGIS_TRACE_STOREFRONT=1 AEGIS_TRACE_HD=1 \
  AEGIS_WEATHER_EVIDENCE_DIR="$out" .build/release/aegis-demo --snapshot-weather-check
swift test -j 2 --filter SceneTrace
```

The first three images hold the camera, seed and jitter fixed. Compare
`oneBounce` and `twoBounces`, then `twoBounces` and `glazed`. Each change
must exceed 0.0001 mean absolute linear RGB difference. `reconstructed`
uses 16 frames from a repeating four-phase 960×540 sequence. More than half
the 1920×1080 output pixels must retain at least eight frames. `approach`
follows eight camera steps with both accepted and rejected history.
A cut back to the start must exactly reproduce the first glazed image.

Separate Metal tests isolate a green return path with an absorbing
negative control, a moving reflected edge on a stationary mirror,
an off-camera source reflected in a pane, a centered opening, and
recovery from invalid animation inputs. A high-frequency checker
compares 16×16 input reconstructed at 32×32 against native 32×32
rendering. Its mean absolute red error after 32 frames must be below
60% of the first phase error. This small reference tests detail recovery.
The storefront checks measure repeatability and history use at 1080p,
not native 1080p equivalence, physical presentation or sustained performance.

## Native 3840×2160 trace

Use a fresh output directory for the [UHD reference](../adr/0223-native-trace-motion.md).
Allow for the full-size GPU resources and CPU copies. This is an offline
check in the native sample with synchronous readback.

```sh
swift build -c release -j 2
out=$(mktemp -d)
AEGIS_STOREFRONT=1 AEGIS_TRACE_STOREFRONT=1 AEGIS_TRACE_4K=1 \
  AEGIS_WEATHER_EVIDENCE_DIR="$out" .build/release/aegis-demo --snapshot-weather-check
swift test -j 2 --filter SceneTrace
```

The detailed scene adds street returns, opposite windows, folded leaves,
varied timber and paving, angled display panes and a small diagnostic
skinned pennant. The `exterior` frame accumulates six samples. More than
half the output must retain all six. The three `move` frames change both
the camera and clip time. Each must reuse some history and discard some.
A cut must reproduce the first sample exactly, including history length.

The moving-edge control compares 16 positions with analytic diagonal
coverage and requires squared error below 55% of unfiltered point sampling.
The reflection control compares eight seeds at four positions with disjoint
reference seeds. The skin test requires reuse on at least 26 newly occupied
limb pixels and fresh uncovered background. Opacity tests cover crossing
layers, shared edges, a submicrometre gap, zero coverage and overflow.
They do not establish a general refractive material model, per-texel alpha,
animated human quality, a full city environment or physical display timing.

## Subpixel movement on leaves, rails and wet pavement

Run `.build/release/aegis-demo --snapshot-weather-check --fine-edges` after
a release build. Set `AEGIS_WEATHER_EVIDENCE_DIR` to a new empty directory
to save both endpoints. This separate diagnostic does not run or replace
the ordinary weather acceptance check.

For source-built static sRGB scenes, initialize `SceneSnapshotRenderer`
with `spatialResolveMeshes:` and a renderer budget. Check
`canResolvePortrait` before allocating enlarged targets. The same
`encodePortraitResolve` method accepts the completed scene without a
character. Keep the direct initializer and ordinary target if the source
pipeline or enlarged targets are unavailable. The diagnostic requires
both filters and fails if either is unavailable.

The lab renders 12 views spaced 3 mm apart with fixed light and weather,
plus an exact return to the first frame. Each view pairs the full scene
with four controls. Remove the leaves or thin railing, replace wet film
with legacy wet roughness, or switch panel reflections to point responses
while retaining the same lights and film. Compare the same 1280 × 720 source sampling
grid resolved to 640 × 360 in linear light using box or Gaussian weights.
For each feature subtract the control from the full image in signed RGB
code values. Contrast is the sum of absolute differences. Variation sums
the absolute second temporal differences of that signal. Require at least
75% of box contrast, lower variation and lower variation per unit contrast.
These measures include real motion. They do not isolate shimmer completely.

The 122 camera-sweep frames and 11 wind frames use a 16 MiB renderer budget, one extra draw per
frame and 8,294,400 logical bytes for color, depth and the resolved image,
plus a 921,600-byte readback buffer. The visibility test covers opaque
leaves and narrow slats.

The separate fixed-camera wind pass samples one FoliagePatch gust at
one-second intervals through its eight-second cycle. A 10 m/s +X wind
drives one vertex blend for the two planters. The preloaded target rotates
48 blades about their roots with height-dependent compliance. Check fixed
roots, tip travel at most 60 mm and root-to-tip length within 0.01 mm at
the endpoint. Intermediate blends interpolate along chords. Each adjacent
pair must change at least 16 pixels by three or more code values in at
least one RGB channel. The loop must reproduce its first frame exactly and
zero wind must restore the still frame. Compare leaves-calm and leaves-wind
in the capture directory. This checks coarse gust motion only. It does not
establish frame-rate stability, independent tree dynamics, alpha-tested
vegetation, curved mirrors, display presentation or sustained frame time.
