# Courtyard House

This original, procedural AEGIS sample exercises a furnished home at walking scale. It uses the existing native snapshot host, action bindings, fixed simulation clock, checkpoint store and Metal renderers. The property, objectives, figures and controls live in the sample. The art is diagnostic.

## Play

```sh
swift build -c release -j 2
.build/release/aegis-demo --residential-lab
```

By default, `--residential-lab` launches on the upgraded **Forward+ V2** production pipeline (`HomeProductionApp` + `HomeProductionRenderer`): unified `UInt32` geometry with MikkTSpace tangents (`TangentSpaceBuilder`), mipmapped PBR `texture2d_array` atlases (sRGB albedo, tangent normal, ORM), weather-matched prefiltered sky specular cubemaps (`IBLSpecEnvironment`), 4-cascade 2048 px texel-snapped `depth2d_array` PCF 3×3 CSM shadows (`CascadedShadowPlan`), localized 12×4×14 L2 SH `IrradianceProbeGrid` GI, `ClusteredLightGrid` dynamic local lights (16×9×24 froxels), `GPUCullPass` + `HiZOcclusionPass` indirect drawing (opaque + translucent glazing/water), roughness-masked `ScreenSpaceEffectsPass` (GTAO + 24-step SSR + exponential volumetric fog/Mie scattering coupled to `WeatherConsequenceState`), single Bloom + AgX resolve (with optional MetalFX 2× temporal reconstruction), and `HomeAudio` (`SpatialAudioEngine` + `AudioMixRuntime`). Pass `--no-mfx` for native 1080p or `--legacy-renderer` to opt back into the original SDR `SceneSnapshotRenderer` host.

## Forward+ V2 verification and M1 Max measurements

```sh
.build/release/aegis-demo --residential-v2-check
.build/release/aegis-demo --residential-v2-check --mfx
.build/release/aegis-demo --residential-v2-check --4k
```

Set `AEGIS_WEATHER_EVIDENCE_DIR` to write PNG captures (`v2-living`, `v2-garden`, `v2-kitchen`, `v2-deck`, `v2-rain`, `v2-night`, `v2-evening`, `v2-parking`, `v2-portraitM`, `v2-portraitF`). The check verifies audio/gameplay triggers (`steps`, `doors`, `greet`, `splash`), ablations (CSM, Probe GI, GTAO/SSR/Fog, Rain, Night), and runs a 4-warmup / 24-sample camera-pan benchmark.

Offscreen Apple M1 Max measurements on branch `feat/courtyard-house-aa` (193,861 vertices, 199,127 triangles, 364 batches, 218 active instances, 29 albedo / 19 normal / 5 ORM mipmapped slices [17.67 MiB], 27 clustered lights, 4-cascade 2048 px CSM, 12×4×14 L2 SH probe GI):

| Mode | Render | Output | CPU encode p50/p95 | GPU p50 / p95 / max | p50 FPS |
| --- | --- | --- | --- | --- | --- |
| Native 1080p | 1920×1080 | 1920×1080 | 0.639 / 0.757 ms | 18.121 / 25.716 / 27.282 ms | 55.2 |
| MetalFX 2× 4K (`r2`) | 1920×1080 | 3840×2160 | 0.635 / 0.713 ms | 33.790 / 39.312 / 39.847 ms | 29.6 |
| Native 4K | 3840×2160 | 3840×2160 | 0.616 / 0.730 ms | 60.488 / 73.935 / 84.934 ms | 16.5 |

These are offscreen synchronous readback timings, not sustained presented display captures. While the rendering, lighting, weather, and spatial-audio pipeline uses the full Forward+ V2 stack, the Courtyard House characters (procedural torsos/garments and CC0 MakeHuman heads), foliage cards, and coupe remain diagnostic sample assets rather than final AAA photographic production art.

Walk from the living room to the patio, open the sliding doors, greet your partner on the deck, optionally press E again to invite the partner along the deck, enter the pool and return to the living room. Use the front door for the garden. Take the stairs on the right from the front of the house, then circle back along the landing for the roof. The balcony opens from the upstairs hall.

| Keys | Action |
| --- | --- |
| W A S D, Space | Move, hold Space to run. Crossing the pool edge switches to swimming. |
| Arrows | Look horizontally and vertically |
| E | Use the nearby entry or patio door, greet the partner, or sit in and exit the parked coupe |
| C, G | Toggle camera or swap the two adult roles |
| T, L | Cycle clear, rain and night or toggle local lights. Emissive fittings stay visible. |
| R | Reset the walk and objective |
| P | Save once when launched with `--record`. Wait for “Saved” before quitting. |

Use an unused directory in a private location for a disposable session. Recording refuses existing directories. A restored session is read-only. Default play does not save.

```sh
.build/release/aegis-demo --residential-lab --record ./courtyard-take
.build/release/aegis-demo --residential-lab --restore ./courtyard-take
```

## Windowless verification

```sh
.build/release/aegis-demo --residential-check
.build/release/aegis-demo --residential-check --4k
```

Set `AEGIS_WEATHER_EVIDENCE_DIR` to an existing empty directory for PNG output. Each check drives the same action handler through doors, greeting, pool, return, stairs, rooms and reset, round-trips a disposable checkpoint and checks focus loss. The test then compares fixed offscreen views and times 12 camera pan frames with synchronous readback. The optional 3840 × 2160 check uses native targets. The default is 960 × 540.

The pool reference accumulates 16 stationary frames with two diffuse bounces and reflection filtering. The smaller check also records a six-frame moving trace, tests rejected and retained history, then cuts to the pool. The traced view uses one rear glazing sheet. The raster views include four additional front panes. Disabling the extra windows, the gradient skylight or the sunlight blockers must change the front image. Restoring all three must reproduce it exactly. The pool reference is exported with a filmic curve in `poolTrace.png` and with the same clamped sRGB transfer as the live SDR target in `poolTraceSRGB.png`. The latter removes a display-curve difference. The two renderers still differ in geometry support, material shading and light transport.

## Front camera pass and MetalFX

The following optional commands require Metal. Use a fresh evidence directory for each run. FFmpeg is only used to encode the movie.

```sh
.build/release/aegis-demo --residential-temporal-check
set -o pipefail
.build/release/aegis-demo --residential-front-frames |
  ffmpeg -nostdin -f rawvideo -pixel_format bgra -video_size 3840x2160 -framerate 30 -i pipe:0 \
    -an -vf "scale=out_color_matrix=bt709,format=yuv420p" -colorspace bt709 \
    -color_primaries bt709 -color_trc iec61966-2-1 -c:v libx264 -threads 4 \
    -preset veryfast -crf 15 -movflags +faststart -n courtyard.mp4
```

The movie emits 360 native raster frames to a pipe. A daylight approach starts beyond the garden wall and cuts to an evening retreat. The camera moves independently of the frozen simulation. The encoded 30 fps timeline carries no display timing evidence.

The separate camera test uses HDR color and stored depth at 2560 × 1440, eight subpixel shifts and the existing MetalFX temporal pass for 3840 × 2160 output. It measures the sign and range of the central motion vector and requires reset motion to be near zero. A front camera cut must reproduce the initial SDR readback. In addition to the six output readbacks, the four cut frames reuse the output staging buffer to compare SHA-256 digests of the source HDR color and depth. Both the entrance and pool must reproduce their respective inputs exactly. Five more frames cover a deck strafe, partner rotation, a wave mesh change, stationary reuse and reset. On a supported macOS 14.4 or later scaler, the check projects the changed instances at their old and new poses into the current camera. It marks padded bounds of each old and new projected triangle in a reactive mask. The wave replacement must cover fewer pixels than whole-mesh rectangles. Both masks use identical dilation. It checks the mask format and bounded coverage. Unsupported reactive scalers use a full reset on change. The diagnostic uses serial CPU uploads and camera reprojection. Mask admission does not establish ghosting quality or skinned velocity. The initial pool readback must repeat exactly after reset. This check leaves the interactive renderer unchanged. A failed or unsupported scaler check does not switch the playable renderer. See [Apple’s MetalFX presentation](https://developer.apple.com/videos/play/wwdc2022/10103/) for the input conventions.

## Visual regression review

Build the current checkout in release mode first. Keep the output local.
The default captures two 960 × 540 replays. Add `--full` to capture two
3840 × 2160 replays and eight native/MetalFX pairs. The full run needs
the [native trace budget](../adr/0223-native-trace-motion.md) and a supported
temporal scaler. Leave at least 1 GiB free for the local report and images.

```sh
swift build -c release -j 2
out=$(mktemp -d)
python3 -B Scripts/benchmark-courtyard.py "$out/first"
python3 -B Scripts/benchmark-courtyard.py "$out/second" --baseline "$out/first/current"
python3 -B Scripts/benchmark-courtyard.py "$out/uhd" --full
```

Open `index.html` inside a report directory. Choose a comparison, select a
view and drag the divider or use the arrow keys. Follow the image links for
full resolution. Keep the directory together. The JSON records the checkout
base and dirty flag, executable and packaged asset/shader hashes, GPU, OS,
active mode, thresholds and paired measurements. Rebuild after any source
change. A clean checkout alone cannot prove which Swift code built a binary.

* Exit 0 covers the selected automated checks. Exit 1 records threshold
  failures. Exit 2 means the run was incomplete. A failed launch or unsupported
  device can leave partial captures and logs, never a replacement baseline.
* The replay must match in decoded sRGB across all 23 raster views and
  both pool trace outputs, plus the moving front reference at the smaller
  size. The optional baseline compares the 23 raster views against a trusted
  pre-existing directory. Use the same route, dimensions, environment and
  camera settings. Preserve the previous revision separately. The tool
  never accepts or updates a baseline on the reviewer's behalf.
* The regression limits are 0.01 mean absolute RGB error on a zero-to-one
  scale, minimum 0.97 mean block SSIM, and at most 0.02 RGB error in a
  centered square about one quarter of frame height across for portraits.
  SSIM uses non-overlapping 8 × 8 blocks of sRGB luma, population moments,
  and constants 0.01² and 0.03². The lower-face control separately requires
  a change of at least two code values on one channel across 5% of its
  region at a fixed head and hand transform. Review the crops for appearance.
* `--residential-temporal-check --paired` needs an empty
  `AEGIS_WEATHER_EVIDENCE_DIR`. The benchmark supplies it. Compare frames
  0, 15, 16, 17, 18, 19, 20 and 21 at 3840 × 2160 against zero-jitter native
  raster. The input to MetalFX is 2560 × 1440. Require RGB error ≤ 0.035
  and mean block SSIM ≥ 0.85. For adjacent frames 17–20, require the mean
  absolute change in signed luma error ≤ 0.045. This screen-space signal
  can flag instability but cannot isolate ghosting. Both paths must repeat
  the two cuts exactly. Native 19 and 20 must match when stationary.
  These are regression budgets for the lab, not human perception thresholds.
* The optional `--photos DIR` compares rights-cleared registered photographs
  for garden, parking, lounge and kitchen. Supply one same-size sRGB PNG
  per view and a local `references.json` keyed by those four basenames
  without the extension. Each value needs `kind` set to `registered photograph`,
  the file's lowercase `sha256` and nonempty `source`, `rights` and `alignment`
  strings. Confirm rights, lens, lighting, crop and registration manually.
  A matching digest cannot prove provenance. Photographs stay outside the
  output. Interpret their measurements manually, never as a realism score.
* For optional physical evidence, use `--bundle DIR --profile FILE` with the
  [existing three-run protocol](physical-mac-performance-capture.md) and
  a clean matching build. Use scene ID `courtyard-house` and 3840 × 2160
  output at 60 FPS. No profile or live capture is manufactured here.
  The display preflight only evaluates the current mode for the native M1 Max
  target. Both the pan totals and paired timings include synchronous readback.
  Paired timing also includes partial PNG I/O. Neither measures fresh FPS.

## Scope

The stair and pool transitions use authored support surfaces. The partner can follow on the deck, yield, take shelter and move poolside. The figures use sampled procedural poses. The water cycles through eight surface meshes with normals derived from the wave field. Rain streaks cover the pool area when the camera is outside the rear glazing. Ground-floor paving includes baked contact shading. The house and figures cast approximate directional shadows from selected boxes. They cannot represent detailed limb contact or general dynamic global illumination.

The [raster skylight](../adr/0132-snapshot-metal-library-artifact.md) changes with weather. The sample derives roughness and tangent-space relief from four procedural finishes. The pool and walnut have a clearcoat layer. Reflected sky uses the blocker approximation, without general scene reflections or water transmission. The leaf surfaces have curved shading normals. The pool combines five periodic wave components with a 192 × 192 tangent normal map for each of eight phases. The coating follows the geometric normal while the sky occlusion proxy follows the detail normal. Their highlights can diverge. The partner captures are fixed inspection cameras. A regression compares the actual sole vertices of each standing figure with all four greeting poses. It also compares indexed shirt UVs against the idle pose across both 21-pose sets.

The house, coupe and streetscape use original geometry. References for the layered landscaping, timber screens and deep overhangs include [Rushi Shah Architects and Tattva Landscapes](https://www.archdaily.com/1012606/the-courtyard-house-rushi-shah-architects-plus-tattva-landscapes) and [tHE gRID Architects](https://www.architecturaldigest.in/content/never-hot-bungalow-ahmedabad-perfect-summer-sanctuary/). The additional plant, surface and sky sources are listed below.

Production human and landscape assets, full moving-surface history, whole-property weather, general NPC navigation and sustained display testing remain open. Follow the [physical capture contract](physical-mac-performance-capture.md) before making cadence claims.

## Cooked planting and lighting

The reference uses one original fluted planter mesh four times. The walking renderer replaces two of these with the potted Haworthia described below. The model is
decorative, with camera bounds only to preserve the walkable area of existing
checkpoints. The saved Blender file is editable. Rebuild from the repository
root using Blender 5.3 and a new directory for each cook.

```sh
out=$(mktemp -d)
for take in a b; do
  /Applications/Blender.app/Contents/MacOS/Blender --background --factory-startup --disable-autoexec \
    --python-exit-code 1 --python Scripts/generate-house-planter.py -- "$out/$take" || exit 1
  .build/release/aegis-benchmark --compile-static-gltf "$out/$take/planter.gltf" "$out/$take/planter.mesh.json" || exit 1
done
cmp "$out/a/planter.gltf" "$out/b/planter.gltf"
cmp "$out/a/planter.mesh.json" "$out/b/planter.mesh.json"
cmp "$out/a/planter.mesh.json" Samples/NativeWindow/HouseFixtures/planter.mesh.json
```

The residential check separately disables the planters and indirect light
in front and rear views, then demands exact recovery. Four authored +Z
rectangles approximate light reflected by the front brick pier, upper fascia and exposed
rear wall. Directional exposure scales incident sunlight before the diffuse
bounce. These panels do not test visibility through intervening partitions.
The triangle reference uses its own lighting and opts into the [wider
tree](../adr/0221-scene-trace.md).

## Palm assets and daylight

Four garden instances share two original, metric Blender exports. The near
model has 416 separate leaflets and 1,000 triangles. The 200-triangle version
uses continuous blades. Selection uses eye distance below 14 metres for the
near mesh. Both packs remain resident. This discrete switch can pop and
does not measure streaming savings. The trunk collision volumes stay fixed.
The front view forces distant geometry and requires byte-exact recovery.

Use Blender 5.3 and the release compiler from the repository root.

```sh
out=$(mktemp -d)
for take in a b; do
  /Applications/Blender.app/Contents/MacOS/Blender --background --factory-startup --disable-autoexec \
    --python-exit-code 1 --python Scripts/generate-house-palm.py -- "$out/$take" || exit 1
  for mesh in palm-near palm-far; do
    .build/release/aegis-benchmark --compile-static-gltf "$out/$take/$mesh.gltf" "$out/$take/$mesh.mesh.json" || exit 1
    cmp "$out/$take/$mesh.mesh.json" "Samples/NativeWindow/HouseFixtures/$mesh.mesh.json" || exit 1
  done
done
```

The raster daylight vault is a textured backdrop. The triangle reference
uses its own environment. The two front trunks cast box shadows. Leaflets
do not cast individual raster shadows. The returning wave changes the
pool normal map. It does not simulate reflected scene geometry. The reference uses a reduced head mesh for each character.

## Front border and reflected light

The walking renderer batches nine 96-blade grass clumps. Eight broadleaf
shrubs sit inside the garden and three beyond the fence. Twisted blades,
curved tips and flowering stems vary between clumps.
The same planting centers drive a baked contact falloff
on the lawn. This detail layer is decorative and omitted from the bounded
triangle reference along with the sky vault. The rectangular brick map
uses 256 × 1024 texels for the tall pier. It repeats a 256 × 256 CC0 brick
tile four times vertically. Material values remain artistic estimates.

With a snapshot skylight, the Metal surface shader fades box shadows inside
their projected edges. Glass rays use those boxes to attenuate the incident
sky, leaving sheet transmission and separate panel highlights intact.
The sheet radiance follows the selected weather. The entry sconces and
first pair of path lights supply rectangular highlights. These approximations
cannot reflect arbitrary geometry or occlude individual light sources.

The residential check independently suppresses the fine grass layer and
front reflected environment and requires pixel changes and exact recovery.
The Metal test below samples the center ray against clear, half-covered
and covered reflected sky and checks the legacy path without a skylight.

```sh
swift test -j 2 --filter SceneEnvironmentTests.testReflectedSkyUsesBlockerSilhouetteAndRestoresClearPane
```

## Photographic surfaces and neighborhood

The original surface cook uses three assets under [Poly Haven's CC0 license](https://polyhaven.com/license).
Only the packed runtime derivatives ship. No network access is needed to play.

| Asset | Author | Use |
| --- | --- | --- |
| [Leafy Grass](https://polyhaven.com/a/leafy_grass) | Charlotte Baglioni | Lawn with a green tint and baked planting contact |
| [Concrete Floor 01](https://polyhaven.com/a/concrete_floor_01) | Rob Tuytel | Individually cropped approach slabs |
| [J&E Gray Park](https://polyhaven.com/a/je_gray_park) | Greg Zaal | Daylight background from the 1K Radiance HDR |

Both surface captures cover two metres per side. The diffuse planes are
sRGB. The linear normal and roughness planes use the house tangent frame
and a dielectric metalness of zero. Normal strength and tint are artistic
choices. These are not measured BRDFs. The daylight backdrop uses a fixed
exposure and shoulder. It does not drive the scene lighting. Neighboring
houses, road and curbs are decorative geometry outside the walkable area.
The trace reference omits those meshes and the panorama. The two palms
across the road use the near mesh throughout. The original four inside
the garden retain their distance-based selection.

For legacy textured snapshots with a skylight, both SDR and HDR paths
fade undersampled synthetic grain to its mean over a half to one cell
footprint. This keeps the sky from acquiring unfiltered noise. The shader
bindings and ABI remain unchanged. To stay within 64 MiB of logical renderer
resources, the sample stores only the clamped corner texel for linen groups
whose UVs are all zero. UV-mapped furniture still uses the complete weave.

To reproduce the cook with FFmpeg 9.0.2 and Python 3, put the original
1K JPG diffuse, GL normal and roughness files from each texture page
and the 1K HDR in a local directory. The script lists the seven expected
filenames and pins their SHA-256 hashes. Give it a fresh output path.

```sh
out=$(mktemp -d)
python3 Scripts/cook-house-surfaces.py "$inputs" "$out/cooked" || exit 1
for name in meadow aggregate park; do
  cmp "$out/cooked/$name.surface" "Samples/NativeWindow/HouseFixtures/$name.surface" || exit 1
done
```

The residential check rejects changed and truncated bytes, reloads each
valid resource and verifies that removing the neighborhood changes both
the approach and gate views. Restoring it must reproduce the original pixels.
``street.png`` looks back across the street from inside the gate.


## Driveway and garden border

The 3.8 m apron opens onto the road. A separate path leads to the door.
The original coupe is stationary. Player and camera collision use its
conservative envelope. Older checkpoints on the former lawn inside this
envelope move laterally to the clear strip at x = 2.5 m. All other saved
fields and normal validation still apply. A new checkpoint cannot be
created inside the car.

Stand alongside the driver's door on the path side of the car and press
**E** to sit. Arrow keys look around. **E** returns to the same standing
position and **R** resets the walk. Walking and camera switching are disabled
while seated. A checkpoint records the on-foot position. Restoring it starts
outside, even if the checkpoint was made in the seat.

The exterior view composites one outward-facing curved glazing shell
over the cabin. The renderer uses the same two-interface Fresnel response
as planar glazing, with neutral absorption of 0.32 and a reflected sky.
There is no refraction or interior reflection. The seated cockpit retains
its open aperture. The seat change is immediate. The doors, gauges, mirrors
and steering wheel are static. This sample has no driving or animated entry.

## Form, materials and characters

The house uses layered timber screens, a shaded entrance, a woven rug,
shaped cushions and folded bedcovers. [Otla House](https://www.archdaily.com/1020095/otla-house-we-design-studio)
inspired the use of curved timber. The building and furniture geometry are original. The screen, vines, balcony trim, appliances, stair rails, curtains,
headwall and small fittings belong to the raster detail layer. They do not
change the walking envelope. The bounded pool reference omits this layer
and the parked car. Raster lighting uses 18 primary lamps plus the returns
described below. A fixed, directional pool-deck fill approximates extra
light from the open sky in daylight and rain. The fill shares the local
light budget, follows neither camera nor character and has no occlusion
test. The trace retains 12,
including an aggregate island light. The ground and rugs use baked contact
falloff for stationary furniture. Recessed plinths support all three beds. Local lights do not cast detailed shadows.

The two fictional adults use sampled poses with garment coordinates fixed to
the rings of each sleeve and torso. The shirt deforms with shoulder lift,
arm swing and stance. The knit collar follows the neck. These sampled folds
have no cloth solver. The torso, sleeves, hands and fingers remain procedural.
During the greeting the head turns and switches to a fitted expression
with asymmetric lip lift, raised cheeks and lower lids. The offline cook
adds skin grain, freckles or beard shadow and soft facial creases using
the pinned atlas landmarks. This is a discrete pose
change. It does not interpolate expressions or animate individual strands.

The head's skin material uses the engine's pre-integrated diffuse profile
for sun and local lights. A 22 mm convex radius with RGB diffusion lengths
of 2.45, 1.05 and 0.56 mm softens the light terminator. These illustrative
parameters are local to this sample. They do not model measured skin,
transmission through ears or diffusion across texture boundaries. The
regular material response still shades eyes, brows, hair and body.
The characters and architecture remain diagnostic art.

The offline finish cook uses six [CC0 materials](https://polyhaven.com/license)
from Poly Haven. Use the 1K JPEG diffuse, OpenGL normal and roughness maps
for [beige plaster](https://polyhaven.com/a/beige_wall_001),
[rough linen](https://polyhaven.com/a/rough_linen),
[wood table](https://polyhaven.com/a/wood_table_001),
[marble](https://polyhaven.com/a/marble_01),
[red brick](https://polyhaven.com/a/red_brick_03) and
[brown planks](https://polyhaven.com/a/brown_planks_03).
Keep the original filenames in one input directory. The cook checks each
source digest before decoding. With Python 3 and FFmpeg 9.0.2, use a new
output directory for each run. The committed tiles contain 256 × 256 RGB
albedo, normal and scalar roughness data. The plaster cook adds a warm
limewash with periodic trowel marks, uses the scan's red and roughness
channels for grain and boosts the downsampled tangent slopes before
normalizing. This is an authored finish, not measured reflectance.
The sample tints the linen and
repeats the brick vertically and the floor at two-metre intervals.

```sh
python3 Scripts/cook-house-surfaces.py --finishes "$inputs" "$out/finishes" || exit 1
for name in upholstery hardwood stone masonry planks stucco; do
  cmp "$out/finishes/$name.surface" "Samples/NativeWindow/HouseFixtures/$name.surface" || exit 1
done
```

The residential check records kitchen, lounge, suite, cockpit and passenger
views and checks the entry range, seated movement lock, look limits,
on-foot restore, exit, reset and interior lighting recovery.

The raster route adds a body shadow proxy, soft underbody and wheel contact
in the paving and eight instanced succulents. The bounded trace omits these
details and retains bare concrete.
Architectural glass and the pool's clearcoat now reflect finite, front-facing
bounce panels under the snapshot skylight. These panels approximate selected
walls. They cannot reproduce arbitrary moving geometry or refraction.
The sampled figures use separate fingers and turn toward the raised hand.
The smaller trace meshes keep a neutral face.

For the separate offline border cook, use Python 3 and FFmpeg 9.0.2.
Place these inputs in one directory. Source hashes are checked before decode.

* From [ambientCG Ground 037](https://ambientcg.com/view?id=Ground037)
  ([CC0](https://docs.ambientcg.com/license/)), extract the Color, NormalGL and
  Roughness images from Ground037_1K-JPG.zip. The moss is surface
  photogrammetry, rescaled to the narrow garden beds.
* From [Poly Haven Cheiridopsis](https://polyhaven.com/a/cheiridopsis_succulent)
  ([CC0](https://polyhaven.com/license)), use the 1K glTF package.
  Name the descriptor plant.gltf and diffuse JPEG leaf.jpg. Keep
  cheiridopsis_succulent.bin unchanged. The cook takes one opaque primitive
  with 2,566 triangles, without the flower cards. Positions are stored in
  sixteenths of a metre, converted back and scaled for planting at runtime.
  The model's individual scan provenance and leaf transmission are unverified.

```sh
python3 Scripts/cook-house-surfaces.py --border "$inputs" "$out/border" || exit 1
for file in moss.surface succulent.mesh.json; do
  cmp "$out/border/$file" "Samples/NativeWindow/HouseFixtures/$file" || exit 1
done
```

The residential checks write parking.png alongside the existing views.
They toggle the car and succulent instances independently, verify changed
pixels and require an exact return to the original image.

## Courtyard heads and potted plant

The playable scene attaches separate textured adult heads to the existing
21 poses per body. A mixed pair always uses two distinct meshes. The pool
reference uses 1,510 triangles per head. The female and male raster heads
use 4,067 and 3,868 triangles respectively, including their greeting variants. Each has four submeshes for skin, eyes, brows and hair.
Eyes use a clearcoat layer. Hair uses opaque surfaces. The new 4,029-triangle plant occupies one front
and one rear planter position. Existing conservative camera bounds remain.
These are lab assets, with no change to the public mesh format or loader.

The optional offline cook requires Blender 5.3.0 and ffmpeg 9.0.2. The demo
reads the seven bundled packs directly. Stage these inputs outside the repo
for a rebuild. The [cook script](../../Scripts/cook-house-models.py) verifies
each SHA-256 before processing. It accepts only this specific layout.

* From [MakeHuman data at a8bc2d5](https://github.com/makehumancommunity/makehuman/tree/a8bc2d54ff0ac92e78ff71431b1023eda42bf482/makehuman/data)
  place `3dobjs/base.obj` in the input root. Copy the two files
  `eyes/low-poly/low-poly.{obj,mhclo}` as `eyes.obj` and `eyes.mhclo`.
  Keep the four `targets/macrodetails/{asian,caucasian}-{female,male}-young.target`
  filenames at the root. The [asset license](https://github.com/makehumancommunity/makehuman/blob/master/LICENSE.md)
  is distinct from the application code license.
* Save the [CC0 system pack](https://static.makehumancommunity.org/assets/assetpacks/makehuman_system_assets.html)
  archive `makehuman_system_assets_cc0.zip` as `system.zip`. Only the two
  adult face maps, brown eye map, eyebrow005, short04 and bob02 are used.
* In `potted_plant_04/` put [Poly Haven's Haworthia](https://polyhaven.com/a/potted_plant_04)
  ([CC0](https://polyhaven.com/license)) 1K glTF, its `potted_plant_04.bin`
  and the 1K diffuse JPEG as `leaf.jpg`. Keep the glTF name
  `potted_plant_04_1k.gltf`. The cook converts its top-left UV convention
  once on input to match Blender.

```sh
# Run from the repo with HOUSE_INPUT pointing to the staged directory.
out=$(mktemp -d)
for take in a b; do
  blender -b --factory-startup -noaudio -t 2 --disable-autoexec --python-exit-code 1 \
    --python Scripts/cook-house-models.py -- "$HOUSE_INPUT" "$out/$take" || exit 1
done
for file in "$out/a/"*.mesh.json; do
  cmp "$file" "$out/b/${file##*/}" || exit 1
  cmp "$file" "Samples/NativeWindow/HouseFixtures/${file##*/}" || exit 1
done
```

The Blender file retains editable geometry and UVs. The mesh packs carry
the engine textures and material values. The coupe uses curved transparent
windows, shaped lamps and profiled wheels. The lounge adds rounded seating,
a draped throw, tableware and fixed tabletop contact shading. The upstairs
beds use folded quilts. These contacts do not move with loose objects.

## Raster light return check

Eight floor, deck and worktop samples receive direct light from the current
lamp set. Outdoor samples also receive sky and sun. Box tests reject
occluded lamp and sun paths. Each lit patch emits one upward cone through
the existing local light selection. No secondary light feeds another patch.
This bounded one-bounce approximation can leak across partitions. It does
not replace the separate path-traced reference or add per-pixel shadows.

The residential check writes `portraitF.png` and `portraitM.png` plus
`smileF.png` and `smileM.png`. It compares each greeting against the same
arm pose and head angle with the expression disabled, then verifies recovery.
For the parked car, removing the glass and removing the cabin independently
must change the exterior shot. Restoring both must recover it exactly.

For the two neutral portraits, the check disables the floor returns and
the deck fill separately. At least 25% of a face-centred square
one tenth of the image height across must change by two or more code
values in at least one colour channel for each control, with a positive
contribution required from the deck fill. Restoring the lights must reproduce
the whole image byte for byte. This checks that the path contributes to
the subject. It cannot grade realism.

The snapshot renderer uses the same explicit UV gradients for textured
metallic-roughness materials with or without normal and factor maps.
Interpolating on the current triangle keeps the mip footprint local to
narrow leaves and timber slats. The living room reset in `--residential-check`
covers the mapped rear screen through glass after the portrait camera cuts.
The entrance reset in `--residential-temporal-check`
exercises this case with the scanned plant in front of the timber screen.
A mismatch in HDR colour or depth before scaling fails the run even if the
two final SDR images look the same.

## Experimental local-light floor occlusion

`aegis-demo --residential-lab --local-light-shadows` opts the existing two
floor slabs into hard box visibility for snapshot point and spot lights. It
uses the same boxes for sunlight and CPU bounce in both modes, adds no shadow
proxies, and leaves the default house unchanged. The option cannot currently
be combined with checkpoint recording or restoration. It does not shadow
unrepresented walls, provide soft shadows or resolve indirect-light transport.

The ordinary residential check compares night views on both floors, checks
the unchanged box count and flag-off recovery, and removes the local direct and
bounce lights for a no-light control. It saves paired local-shadow images when
`AEGIS_WEATHER_EVIDENCE_DIR` is set. Run the separate paired timing with:

```sh
.build/release/aegis-demo --residential-check --local-light-shadows --4k
```

The timing includes the offscreen render and GPU readback. It is not a
presentation or frame-rate measurement. On one M1 Max run based on engine
revision `0b0255f822edf5134a02cf63a51bfd106e99d42e`, five warmups and 30
alternating samples gave GPU p95 14.51 ms off and 18.55 ms on at 3840×2160.
The result missed the frozen 20% relative ceiling, though it was below the
33.34 ms absolute ceiling. It does not qualify the option for default use.
An enabled-box mask reduced this cost in a later matched offscreen run; its
measurements and remaining limits are recorded in [ADR 0262](../adr/0262-local-occluder-mask.md).
The extra four 4K capture buffers add roughly 127 MiB outside the reported
logical renderer resources. Matched images showed a darker upstairs bed and
floor; without an independent lighting reference, this is not a visual-quality
acceptance or proof that all light leakage is resolved.

### Reduced-house contribution-signal preflight

`aegis-demo --residential-light-reference` compares one authored lamp at a
time in three fixed reduced-house views. Both renderers receive the same
camera, instances and light. The zero-intensity control retains the light
record; trace history is reset and the dark result must recover exactly. The
preflight is bounded to 320×180, the existing 64-mesh and 32,768-triangle
trace limits, and the existing house renderer budgets. It uses no glass,
indirect sampling or reflection sampling.

The JSON report classifies red-channel lamp contributions only on pixels
where the raster contribution meets the stated threshold. It reports excluded,
ambiguous and anomalous pixels separately and rejects an empty comparison.
The trace and raster still differ in material and texture handling, and the
preflight does not establish that a pixel hits the same primary surface in
both. A high or low contribution is therefore not a geometric visibility
verdict. The result is neither an independently authored photographic
reference nor evidence of visual quality, presentation or release readiness.

The report separately audits a fixed 50-pixel grid with a bounded CPU triangle
query, trace hit guide and stored raster depth. It excludes ambiguous edges,
ties, endpoints, skin receivers, out-of-range lights and backfaces, then
reports open and covered geometric segments. Depth-consistent samples do not
prove raster primitive identity, and these 50 samples are not the full-image
signal categories. See [ADR 0263](../adr/0263-bounded-primary-hit-audit.md).

The repeatability and malformed-argument controls can be run explicitly:

```sh
AEGIS_TEST_HOUSE_LIGHT_REFERENCE=1 python3 Scripts/test-demo-arguments.py \
  .build/release/aegis-demo DemoArgumentsTest.test_residential_light_reference
```

In two identical local runs on M1 Max with macOS 27.0.1, the ground
same-floor view had both signal bands among 35,855 eligible pixels. Both
upstairs views were low-only among 14,690 and 20,813 eligible pixels. These
are contribution categories, not counts of correct or incorrect shadows;
they leave the upstairs comparison inconclusive. The tested executable's
SHA-256 was `6f666db69bbf9f05056d1d76e41dd164c355324ec87f0f06faa2755ee3c076b8`
and the preflight source's SHA-256 was
`4197024cb93b35d8682d2c5e67664c6a98e2b2806461bc5721558da7ce56b887`, based
on engine revision `d7147d670f93e337cd78fb60577638d1ce15a857`. These local
runs are not a registered evidence packet or a qualification.
