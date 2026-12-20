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

The pool reference accumulates 16 stationary frames with two diffuse bounces and reflection filtering. The smaller check also records a six-frame moving trace, tests rejected and retained history, then cuts to the pool. The traced view uses one rear glazing sheet. The raster views include four additional front panes. Disabling the extra windows or the sunlight blockers must change the front image. Restoring both must reproduce it exactly.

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

The separate camera test uses HDR color and stored depth at 2560 × 1440, eight subpixel shifts and the existing MetalFX temporal pass for 3840 × 2160 output. It measures the sign and range of the central motion vector and requires reset motion to be near zero. The final cut must reproduce the initial SDR readback. A failed or unsupported scaler check does not switch the playable renderer. See [Apple’s MetalFX presentation](https://developer.apple.com/videos/play/wwdc2022/10103/) for the input conventions.

## Scope

The stair and pool transitions use authored support surfaces. The partner can follow on the deck, yield, take shelter and move poolside. The figures use sampled procedural poses. The water cycles through eight surface meshes with normals derived from the wave field. Rain streaks cover the pool area when the camera is outside the rear glazing. Ground-floor paving includes baked contact shading. The house and figures cast approximate directional shadows from selected boxes. They cannot represent detailed limb contact or general dynamic global illumination.

The front studies use original geometry. References for the layered landscaping, timber screens and deep overhangs include [Rushi Shah Architects and Tattva Landscapes](https://www.archdaily.com/1012606/the-courtyard-house-rushi-shah-architects-plus-tattva-landscapes) and [tHE gRID Architects](https://www.architecturaldigest.in/content/never-hot-bungalow-ahmedabad-perfect-summer-sanctuary/). No external meshes or photographs ship with the sample.

Production human and landscape assets, full moving-surface history, whole-property weather, general NPC navigation and sustained display testing remain open. Follow the [physical capture contract](physical-mac-performance-capture.md) before making cadence claims.
