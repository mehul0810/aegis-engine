# Courtyard House

This original, procedural AEGIS sample exercises a furnished home at walking scale. It uses the existing native snapshot host, action bindings, fixed simulation clock, checkpoint store and Metal renderers. The property, objectives, figures and controls live in the sample. The art is diagnostic.

## Play

```sh
swift build -c release -j 2
.build/release/aegis-demo --residential-lab
```

Walk from the living room to the patio, open the sliding doors, greet your partner on the deck, optionally press E again to invite the partner along the deck, enter the pool and return to the living room. Use the front door for the garden. Take the stairs on the right from the front of the house, then circle back along the landing for the roof. The balcony opens from the upstairs hall.

| Keys | Action |
| --- | --- |
| W A S D, Space | Move, hold Space to run. Crossing the pool edge switches to swimming. |
| Arrows | Look horizontally and vertically |
| E | Use the nearby entry or patio door, or greet the partner |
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

The separate camera test uses HDR color and stored depth at 2560 × 1440, eight subpixel shifts and the existing MetalFX temporal pass for 3840 × 2160 output. It measures the sign and range of the central motion vector and requires reset motion to be near zero. A front camera cut must reproduce the initial SDR readback. Five more frames cover a deck strafe, partner rotation, a wave mesh change, stationary reuse and reset. On a supported macOS 14.4 or later scaler, the check projects the changed instances at their old and new poses into the current camera. It marks padded bounds of each old and new projected triangle in a reactive mask. The wave replacement must cover fewer pixels than whole-mesh rectangles. Both masks use identical dilation. It checks the mask format and bounded coverage. Unsupported reactive scalers use a full reset on change. The diagnostic uses serial CPU uploads and camera reprojection. Mask admission does not establish ghosting quality or skinned velocity. The initial pool readback must repeat exactly after reset. This check leaves the interactive renderer unchanged. A failed or unsupported scaler check does not switch the playable renderer. See [Apple’s MetalFX presentation](https://developer.apple.com/videos/play/wwdc2022/10103/) for the input conventions.

## Scope

The stair and pool transitions use authored support surfaces. The partner can follow on the deck, yield, take shelter and move poolside. The figures use sampled procedural poses. The water cycles through eight surface meshes with normals derived from the wave field. Rain streaks cover the pool area when the camera is outside the rear glazing. Ground-floor paving includes baked contact shading. The house and figures cast approximate directional shadows from selected boxes. They cannot represent detailed limb contact or general dynamic global illumination.

The [raster skylight](../adr/0132-snapshot-metal-library-artifact.md) changes with weather. The sample derives roughness and tangent-space relief from seven procedural finishes. The pool and walnut have a clearcoat layer. Reflected sky uses the blocker approximation, without general scene reflections or water transmission. The leaf surfaces have curved shading normals. The pool combines five periodic wave components with a 192 × 192 tangent normal map for each of eight phases. The coating follows the geometric normal while the sky occlusion proxy follows the detail normal. Their highlights can diverge. The partner captures are fixed inspection cameras. A regression compares the actual sole vertices of each standing figure with all four greeting poses.

The house, coupe and streetscape use original geometry. References for the layered landscaping, timber screens and deep overhangs include [Rushi Shah Architects and Tattva Landscapes](https://www.archdaily.com/1012606/the-courtyard-house-rushi-shah-architects-plus-tattva-landscapes) and [tHE gRID Architects](https://www.architecturaldigest.in/content/never-hot-bungalow-ahmedabad-perfect-summer-sanctuary/). The additional plant, surface and sky sources are listed below.

Production human and landscape assets, full moving-surface history, whole-property weather, general NPC navigation and sustained display testing remain open. Follow the [physical capture contract](physical-mac-performance-capture.md) before making cadence claims.

## Cooked planting and lighting

The house uses one original fluted planter mesh four times. The model is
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
pool normal map. It does not simulate reflected scene geometry. The face
has a shaped brow ridge and remains diagnostic at conversation distance.

## Front border and reflected light

The walking renderer instances two 96-blade grass meshes across the 18
front rosettes and a folded broadleaf shrub at ten positions near the palms.
The same planting centers drive a baked contact falloff
on the lawn. This detail layer is decorative and omitted from the bounded
triangle reference along with the sky vault. The rectangular brick map
uses 256 × 1024 texels for the tall pier. Its running bond, normal and
roughness variation are procedural. Material values remain artistic estimates.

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

The raster route adds a body shadow proxy, soft underbody and wheel contact
in the paving and eight instanced succulents. The bounded trace omits these
details and retains bare concrete. The windshield is an opaque coated material.
Architectural glass and the pool's clearcoat now reflect finite, front-facing
bounce panels under the snapshot skylight. These panels approximate selected
walls. They cannot reproduce arbitrary moving geometry or refraction.
The sampled figures use separate fingers and turn toward the raised hand.
They remain procedural and lack production skin, hair and facial animation.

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
