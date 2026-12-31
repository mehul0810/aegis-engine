# AEGIS Character Lab

Character Lab fits two clothed adult bases and ten variations of each to
the same animation controls. Select a character to compare the face and
body at the same instant. The Swift sample solves the movement and AEGIS
renders the skinned geometry on Metal. Blender is only used during the
offline cook.

## Run the native viewer

From the repository root, set `CAST` to the folder containing the
generated `.acl` files and `catalog.json`, then run

```sh
swift build -c release -j 2
.build/release/aegis-demo --character-lab "$CAST/M00.acl"
```

| Control | Action |
| --- | --- |
| Command-N | Generate the next person with the current locks |
| Up or Down | Cycle available subjects in the current directory |
| Left or Right | Orbit the camera |
| P | Switch between full body and portrait. In Conversation, switch between the group and the central participant. |
| D | In Conversation, place a distraction at the current frame. Press R to clear it. |
| H | Follow the hand or return to the previous framing |
| E, G or F | Inspect the eye, hairline or fingertips on a detailed model. Press the same key to return |
| B | Toggle Gaussian smoothing for a detailed solo model. The title shows Gaussian or Single sample when the larger target is unavailable. Press B again to restore the default. |
| L | Switch between the studio key and a light from the side |
| Space | Pause or play |
| Period | Pause and advance by one frame |
| R | Reset the pose and orbit |
| Escape | Close the viewer |

Reduce Motion starts playback paused. Switching keeps the current frame.
The sample loads the next file beside the current one before replacing
the model. A missing or rejected file leaves the current model selected.

## Inspect the three-person wardrobe

For the production study use the same pinned source directory with the new
wardrobe option. Both clothing choices are separate fitted meshes. The
primary and alternate must share the same rest joints. The standalone
Blender project is optional. Open its Outliner, hide a primary collection
and show its matching `-alt` collection to change outfits. The three
armatures are shared by their respective pairs. Change the cook inputs to
regenerate the runtime files. Editing the Blender review scene does not
update an ACL file.

```sh
work=$(mktemp -d)
for take in first second; do
  blender -b --factory-startup -noaudio -t 2 --disable-autoexec --python-exit-code 1 \
    --python Scripts/cook-character-lab.py -- "$HOUSE_INPUT" "$work/$take" --detail --wardrobe || exit 1
done
diff -rq "$work/first" "$work/second"
export CAST="$work/first"
python3 Scripts/test-character-wardrobe.py "$CAST"
blender -b --factory-startup -noaudio -t 2 --disable-autoexec --python-exit-code 1 \
  --python Scripts/character-wardrobe-blend.py -- "$CAST" "$work/authoring"
.build/release/aegis-demo --character-lab "$CAST/F00.acl"
```

Omit `--detail` to produce a less expensive, seven-material catalog.
Keep all six files together. The three detailed fits are M00, F00 and
M01. The third fit is restricted to its 185 cm preset. Reference
coordinates are the source mesh's fitted helpers in centimetres. They are
not measured anatomical landmarks. The offline fitter checks exposed
skin at seams, bounds garment displacement and distortion, and rejects new
fabric self-intersections in the bind pose. The input garments have some
existing self-contacts. The cook does not establish animated clearance.

In the inspector choose the scenario, subject, outfit, frame and playback
speed. The five lights are studio, grazing, daylight, interior and night.
The skeleton overlay marks planted sole landmarks and the designated palm
point during the hold. Group views use a shared orbit and depth target.
Movement, recovery and replay stop at the last frame. Press Play to restart.
The other takes loop. Keyboard controls also work with the viewport focused.

### Run the ten diagnostics

```sh
demo=.build/release/aegis-demo
"$demo" --character-lab-controls "$CAST/F00.acl"
python3 Scripts/test-character-scenarios.py "$demo" "$CAST"
python3 Scripts/validation-lab.py run --character-pack "$CAST/F00.acl" \
  character-portrait character-anatomy character-movement character-interaction \
  character-recovery character-conversation character-environment \
  character-population character-replay character-sustained > "$work/receipt.json"
python3 Scripts/validation-lab.py table < "$work/receipt.json"
```

The native Validation Lab offers a local file picker for these rows.
The headless catalog accepts scenario IDs and a separate explicit file
argument. It retains the ordered cast digests and per-tick pixel hashes.
It does not accept paths or arbitrary commands from manifests. The
native CLI also produces timing distributions and scenario measurements.

```sh
"$demo" --character-lab-check "$CAST/F00.acl" --scenario portrait --light daylight
"$demo" --character-lab-check "$CAST/F00.acl" --scenario movement --frames all
"$demo" --character-lab-check "$CAST/F00.acl" --scenario population --actors 16
"$demo" --character-lab-check "$CAST/F00.acl" --scenario sustained --cycles 10
"$demo" --character-lab-check "$CAST/F00.acl" --scenario replay --record "$work/fade"
"$demo" --character-lab-check "$CAST/F00.acl" --scenario replay --restore "$work/fade"
```

Use a new, private directory name for each record. The writer refuses
to replace an existing directory. Restore checks the selected rig, clip
contents and expected interrupted fade before comparing the remaining
62 ticks against an uninterrupted player. The in-memory default creates
no save files. These checks cover the clip player only.

| Scenario | What the check exercises | What remains open |
| --- | --- | --- |
| `portrait` | Posed skin, eyes, hair and lashes in the chosen light at 640 × 896 | Calibrated likeness, continuous mouth interior, hairline and tear film |
| `anatomy` | Knee and hip flexion with a fit-specific authored mass profile | Independent measurements, coupled limits and reference-based volume |
| `movement` | Walk, brief unsupported phase, two 12 cm steps, 45° turn, 90 indexed samples | Capture library, general terrain adaptation and dynamic balance |
| `interaction` | Two-link reach, 33-tick palm hold and release on a 30 mm rail | Finger closure, load transfer, attachment and other props |
| `recovery` | Negative support margin, corrective steps and a stable final stance | Impacts, falls, active ragdolls and get-up transitions |
| `conversation` | Three roles, deterministic attention, gesture, gaze, blink and silent visemes | Recorded speech synchronization and independent acting review |
| `environment` | Wetness, haze, pinned guide response and a bounded arm corrective | Garment layering, dynamic body collision and wind calibration |
| `population` | 4, 16, 32 or 64 serial submissions with shared fits and interpolated pose cadence | Per-person visibility proof, geometry LOD, crowd AI and budgets |
| `replay` | Fade interrupted at tick 34, rejection before restore and exact local state | Game-wide saves, world persistence and cross-device replay |
| `sustained` | 1–60 cycles of 96 serial offscreen frames with thermal state sampled at both ends | Interactive presentation, thermal soak and sustained device qualification |

### Anatomy and movement assumptions

The sample assigns 70 kg at 175 cm and scales by the cube of the stature
ratio. This is a geometric convention for the fictional presets. It cannot
estimate a person's mass or distinguish two body compositions of equal
height. Segment fractions and proximal limb centre ratios follow
[Winter, Body Segment Parameters, table 3.1](https://people.stfx.ca/smackenz/courses/HK474/Readings/Winter%202005%20Ch_3%20Body%20Segment%20Parameters.pdf).
The ACL helpers approximate the published endpoints. Spine length apportions
trunk mass. Head, foot and hand offsets remain authored. The binding retains
each side's fitted joints and uses the existing metre-space body sampler.
Invalid rest ordering prevents motor scenario setup.

The scenario script checks 17 joint centres and 16 segment centres within
0.1 mm and masses within 0.00001 kg. The catalog and mesh share a cook.
This verifies transport and arithmetic only. Independent measurements,
clothing clearance and reference-based anatomy remain open under #199.
The motion search adds a two-take control to the 90-sample test. It checks
stationary and forward requests with both feet down and samples the
winning take after a quarter second. The course is still authored.

### Appearance and secondary motion

The detailed head, body and hand charts use authored curvature radii with
the existing RGB diffusion table. Conversation uses horizontal partner
distance for convergence, gaze-following lids, asymmetric brow motion and
layered mouth controls. No new optical model or recorded speech is involved.
The extended rigs use elbow flexion relative to the fitted upper arm and
forearm to drive a masked displacement under 4 mm. This is a surface
corrective. Rear arm and sleeve vertices receive a separate delayed
compression under 2 mm. Two additional cheek controls follow the smile,
jaw and rounded lip cues with a 2.5 mm probe limit. Neither the joint
offsets nor the strongest-weight probes establish anatomical volume,
clothing clearance or measured fat mechanics.

The 36-joint performance rig keeps the original ACL joint indices. At
setup it samples four 96-tick takes and bakes two channels of damped
response per tick (3,072 bytes of Float payload per fit). Scrubbing uses
the absolute tick with no persistent spring state. The ordinary rig skips
this setup. The portrait material uses roughness variation from the four
existing taps, a single-interface pigment offset under the eye highlight,
and symmetric secondary hair lobes for mirrored UVs. These remain
approximations rather than a layered optical or hair simulation.

Weather drives a local wetting and drying response on the guide take.
It changes hair and garment deflection after rain stops. Treadmill effort
drives a damped breathing accent. These four-second loops have no persistent
save data. Population poses keep exact keys when a blink touches the
current sample or either interpolation endpoint. The cadence audit checks
96 ticks at strides 2, 4 and 6. It does not measure pixel ghosting.

The movement take keeps the horizontal delay at 20% of airborne time
and places the top of a rising step at 55% to give the knee longer to lift.
`SkeletalBody.SwingWindow.footTarget` keeps the original 40% peak and 20%
delay unless the caller supplies a `StepTiming`. Descent reverses the timing.
A level step always peaks at 50% and uses the full interval for travel.
A longer delay increases horizontal speed.

On rising steps the lab also calls `StepTiming.footPitch` with 7° of toe
lift and 2.5° of dip. Apply the returned local X rotation at the ankle.
It changes orientation during flight and returns to level for landing.
The audit reports `peakToeLiftDegrees` and `peakToeDipDegrees` from the
solved pose. Discrete ticks can miss the peak of the continuous curve.
The default movement capture keeps eight keyframes. Use `--frames all`
for all 96 ticks and inspect toe lift at 46, 58 and 70 (during the turn)
and the dip at 62. Both modes audit the full course.
Check the whole fitted shoe against the stair edge as well as the planted
ankle after IK. The lab checks shoe vertices and triangle edges at each
tick on its own course. It does not measure ground reaction or model toe
push-off. Different tread dimensions and shoes need their own checks.

During movement the pelvis shifts toward the planted foot before leg IK.
The shift follows the overlap of swing and opposite stance, with zero
correction during flight or double support. The 20 mm cap applies to the
horizontal correction only. IK still adjusts pelvis height for reach.
The audit solves the same 96 ticks with and without transfer. On shifted
ticks it reports mean and worst reduction in lateral distance from the
authored centre of mass to the planted ankle along the shoe’s local
side axis. A negative gain means greater separation on that tick.
This geometric comparison does not measure contact forces or prove balance.

### Conversation

The three-person take runs for 96 ticks at 24 Hz. Press P for the centre
participant. Pause and scrub to a frame, then press D to place a repeating
nine-tick interruption. It replaces the previous manual cue. The actors
respond at different rates. Frame stepping and backward seeks use the same
cached poses for attention. Reset clears the manual cue. This is an authored
exchange with a movable event, without microphone input or generated speech.

The existing conversation controller resolves up to three candidates per
actor per tick. The lab warms it for two cycles before retaining one cycle.
It rebuilds the attention table when the cue or fitted eye heights change.
Joint rotations share the turn between eyes, head and torso. Convergence
uses the target distance. Standing sway moves the pelvis before the two
legs solve against fixed ankle targets. The drift metric measures ankle
centres relative to frame zero and does not measure shoe penetration.

The extended rig keeps existing indices and splits a parent influence only
when a weight slot is free. A shoulder cap follows the speaking gesture and
a curved forehead band follows brow lift. Probe travel is measured against
the parent transform on the same weighted vertex. These probes cannot
establish muscle volume, anatomical accuracy or wrinkle-map quality.
The eyelids follow pitch until a full blink takes precedence. Bilabial
keys briefly narrow the mouth corners. The portrait shader filters the
corneal key reflection by its pixel footprint and varies roughness at
resolved pore floors. These are approximations.

For every tick in the group and close views run the following separately
with fresh evidence directories if writing PNGs.

```sh
"$demo" --character-lab-check "$CAST/F00.acl" --scenario conversation --frames all
"$demo" --character-lab-check "$CAST/F00.acl" --scenario conversation --view listener --frames all
```

For a 30-second route, run
`"$demo" --character-lab-check "$CAST/F00.acl" --scenario conversation --frames exchange`.
Use three distinct detailed cast entries. The middle actor approaches,
joins the repeating exchange, reaches for the existing rail, holds for
33 ticks, releases and walks past it. The CLI checks all 720 poses before
rendering. The limits are 5 mm of horizontal ankle error during the
standing interval, 5 mm of palm error during the hold, less than 1 mm of
rail intrusion on the tested mesh slots and less than 8 cm of root travel
per tick. These are fixture checks. They do not test all clothing or
person-to-person collisions. The camera pulls back on departure. The
last-to-first cut is a reset check, not a seamless loop. With PNG evidence
enabled, use an empty directory and allow several GB of disk space.

Except for the portrait and conversation listener, these checks render at 1920 × 1080. Pixel
checkpoints sample the take. The motor audit evaluates all 96 poses.
Stance error must be at most 5 mm, sole height and stair intrusion below
1 mm, the designated palm error at most 5 mm and projected rail intrusion
below 1 mm. Rail clearance uses skinned skin and hand triangles against
the rail axis across all ticks. The test conservatively includes triangles
straddling an end cap. It does not test cloth, swept motion between
ticks or a closed grip. A negative instantaneous support margin can occur
during travel. A positive final margin does not by itself prove balance.

The shared 512 MiB ledger covers renderer resources across up to four
resident fits and replacement. Peak logical charges and outstanding
leases exclude CPU decoding, the optional supersampling pair, targets,
readback and driver memory. The scratch pair is reported separately.
GPU time sums completed command buffers. Pose CPU time covers sampling
and excludes scene setup, rendering, readback and display. Serial frame
time includes submission and completion. None measures displayed FPS.

The experimental engine interfaces are `AegisAssets.CharacterAssetPack`,
`AegisCore.CharacterFidelity`, the indexed [pose search](pose-search.md)
and the multipart overloads on `AegisMetal.SceneSnapshotRenderer`.
Camera paths, prop layout, clip timing and role cues stay in the native
sample. An internal checksum detects damaged bytes. A consuming tool must
also verify the file against a trusted external digest before installation.
The [qualification contract](capability-qualification-v1.md) requires
independent pinned workloads. Neither a lab receipt nor a Blender preview
can establish Level 3 or Level 4.


## Inspect the original two close-up fits

M00 and F00 also support a separate detailed cook. Use the same pinned
inputs described below and an empty destination. The detailed viewer opens
on the face. Up and Down switch between the two fitted adults. The regular
22-person catalog stays separate.

```sh
work=$(mktemp -d)
blender -b --factory-startup -noaudio -t 2 --disable-autoexec --python-exit-code 1 \
  --python Scripts/cook-character-lab.py -- "$HOUSE_INPUT" "$work/pair" --detail
export CAST="$work/pair"
python3 Scripts/test-character-lab.py .build/release/aegis-demo "$CAST"
.build/release/aegis-demo --character-lab "$CAST/F00.acl"
```

The [portrait cook](../../Scripts/character-portrait.py) builds face and
hand charts with rest-pose cavity shading and local skin roughness. Each
nail has its own enlarged region of the hand texture. The fitted eye uses
a convex corneal normal over the original iris. The low ridge at the edge
of the lower lid and the tapered lashes share the eyelid controls. The
upper control allows a small overlap at closure to seal the corners.
Fine brow hairs use skin weights sampled at the root. Varying the pigment
across each hair ribbon breaks up the underlying fitted shell.
The [portrait shader](../../Shaders/Geometry/Portrait.metal)
uses the same mask for the visible hair and its directional shadow. Only
the skin samples the posed map on the character. Its short-range shadow
filter cannot resolve individual lashes. The material and fitting rules
are specific to this adult pair and their existing UV layout.

At up to 1280 × 1792, the detailed viewer tries to render at twice the
output width and height. The final draw averages each 2 × 2 group in linear
light. The offscreen check reports `samples=4` on this path. If the optional
pipeline or scratch targets are unavailable the lab keeps direct rendering
at `samples=1` for that size. The original catalog always uses one sample.

For a slow camera move, compare the same detailed fit with and without
`--gaussian-resolve`. For example, run
`"$demo" --character-lab-check "$CAST/F00.acl" --eye --gaussian-resolve`.
Use an ACL3 detailed pair. An explicit filter check requires the double-size
pass. It fails with `unavailable` if the lab can only render directly.
The report includes `samples=4 filter=gaussian` on success. Filtered stills
use the suffix `-gaussian`. With `--sequence` the output remains raw BGRA.

For eyelash gaps, run the same shot with `--lash-coverage`. This selects
the solid lash strips of an ACL3 actor. The check reports `coverage=lashes`
and adds `-lashes` to the still names. It works with the default resolve,
with `--gaussian-resolve` and on the direct path. An unsupported fit or
strip layout fails the explicit check. Omit the flag for the original draw.

```sh
"$demo" --character-lab-check "$CAST/F00.acl" --eye --lash-coverage
"$demo" --character-lab-check "$CAST/M00.acl" --eye --profile --lash-coverage
```

For a fitted actor, pass the selected mesh identifiers in `filteredRibbons`
to the multipart renderer initializer with `rig:`. Supply complete paired
strips such as `lashSurface`. Keep the fitted `.eyelashes` region and a
constant opaque `.fiber` texture. See the [layout and depth contract](../adr/0280-ribbon-coverage.md).
The entire cast, the viewer and unselected parts retain their original
rendering unless a caller opts in.

## Rebuild the cast

Use the [courtyard input layout](courtyard-house.md#courtyard-heads-and-potted-plant)
for MakeHuman HM08, the four adult targets, low-poly eye source files
and the CC0 system archive. The plant files are unnecessary. Set
`HOUSE_INPUT` to that local directory. The cook verifies the pinned hashes
in [cook-house-models.py](../../Scripts/cook-house-models.py) and uses the
archive's clothes, shoes, skin, hair, brows and eyes. Keep these inputs
and the generated files outside the checkout.

With Blender 5.3 and ffmpeg on the path, use a new destination per cook.

```sh
work=$(mktemp -d)
for take in first second; do
  blender -b --factory-startup -noaudio -t 2 --disable-autoexec --python-exit-code 1 \
    --python Scripts/cook-character-lab.py -- "$HOUSE_INPUT" "$work/$take" || exit 1
done
diff -rq "$work/first" "$work/second"
export CAST="$work/first"
```

For a fast fitting pass, append specific IDs such as `F00 M03` after the
destination. Edit the corresponding row in
[`PRESETS`](../../Scripts/cook-character-lab.py) to adjust stature, target
mix, breadth, depth, leg proportion, jaw, nose, hair, clothing, complexion,
eyes and dye. The cook fits the garments and anatomy together, writes
the 27 joint landmarks in centimetres and records each file's SHA-256 in
the catalog. Stature runs from the shoe sole to the crown, excluding hair.

## Exercise the renderer without opening a window

```sh
python3 Scripts/test-character-lab.py .build/release/aegis-demo "$CAST"
.build/release/aegis-demo --character-lab-check "$CAST/F00.acl" --portrait --profile
```

With the detailed pair, use one framing at a time. These cameras follow
the animated head or wrist. The same options accept `--sequence`.

```sh
.build/release/aegis-demo --character-lab-check "$CAST/F00.acl" --eye --large
.build/release/aegis-demo --character-lab-check "$CAST/M00.acl" --hairline --profile --large
.build/release/aegis-demo --character-lab-check "$CAST/F00.acl" --fingertips --grazing --large
```

The catalog test expects the complete ordinary catalog or both detailed
fits. It checks truncation, excessive part count, invalid landmarks and
texture dimensions before loading the valid files. Skin seam weights must
match and shared normals must have a dot product of at least 0.999. The
detailed path also checks that the hand chart contains only wrist and
forearm influences, all ten enlarged nail regions on the newer fit, and
that each lash follows its root. It rejects mixed framing flags.
Omit `--portrait` for the body or replace it with `--hand`. Omit
`--profile` for the front view. Add `--grazing` for the second light.
Set `AEGIS_WEATHER_EVIDENCE_DIR` to a dedicated output directory to
save PNGs at ticks 0, 12, 19, 42 and 68. The optional `--sequence` mode
writes 96 raw BGRA frames at 640 × 896 to a pipe or file. Interpret them
at 24 fps. Add `--large` for 1280 × 1792 stills or raw frames. Use a
separate output folder for each resolution because the writer refuses
to overwrite a capture. The offscreen check compares the next loop's initial pixels
to the first frame and rejects an unchanged sampled pose.

The [motion check](../../Samples/NativeWindow/CharacterLabMotion.swift)
solves all 96 instants. Each wrist and ankle must travel over 5 cm, the
lid and smile controls must move and the lowest bound shoe vertex must
stay within 1 mm of the floor. These measurements cover one walking-in-place
loop with a breathing hold, glance, blinks and smile. They do not measure
horizontal foot sliding, prove a human likeness or establish anatomical
accuracy. Hands have no finger joints. Hair follows the head and clothing
follows the body. This original take does not use the new secondary guides.

The [multipart renderer decision](../adr/0270-character-lab.md) describes
the limits. Procedural takes and staging remain sample code. This route does not qualify game integration or display timing.

## Sculpt and reopen a character

Open a detailed pack with `aegis-demo --character-lab FILE.acl`.
Append `--project FILE.character.json` to open an edited actor directly.
Place `--lash-coverage` before `--project` when using both. The starting
pack selects the catalog. The saved model and outfit must still match the
project digest in that catalog. The lab checks these before opening the
window. Use `--character-lab-controls` in place of `--character-lab` for
the same startup path and control checks without presenting the window.
Use the creator to edit a face template, body proportions and colors
independently. The base code selects an asset, with no gender restriction
on the sliders. In Points, drag a marker or type a signed value. Shift-drag
changes depth. Mirror affects paired features and can be turned off for
asymmetry. Compare shows the original mesh. Save a character project before
closing. A PNG records one view and cannot restore the controls.

The V1 project stores signed offsets from −100 through 100 and an exact
pack digest. Its 16 KiB limit excludes mesh and texture data. Keep the local
pack, its matching outfit and any companion models together. A recook with a
different digest requires a new project. The 64-step undo history is local
to this session. Reducing motion starts playback paused.

For the supplied detailed wardrobe, test editing and fresh-process restore
with `python3 Scripts/test-character-design.py .build/release/aegis-demo "$CAST"`.
Use a new empty folder in `AEGIS_WEATHER_EVIDENCE_DIR` with
`--character-lab-design-check FILE.acl --project FILE.character.json`
to inspect the restored design in different expressions, lights and poses.
The snapshots use the Metal lab renderer without presenting a window.
The motor measurements on the original rig do not certify contact or
garment fit for an arbitrary edited mesh.

### Save a 4K studio study

With one detailed actor in Portrait, choose **Save PNG** and use the size
menu in the save panel. The default portrait stays at 640 × 896. **4K
landscape** renders a new 3840 × 2160 image at the same vertical field of
view, showing more of the scene on each side. It uses the current camera,
pose, design and light on a separate copy of the actor. It always samples
at the output resolution. If there is insufficient budget, return to the
portrait size or retry after freeing resources.

For a repeatable offscreen comparison, point `pack` at a detailed fitted
ACL3 pack, and `project` at one of its saved designs. Use a fresh output
directory for each study.

```sh
out=$(mktemp -d)
for mode in native adaptive; do
  AEGIS_WEATHER_EVIDENCE_DIR="$out" .build/release/aegis-demo \
    --character-lab-check "$pack" --uhd "$mode" --lash-coverage \
    --project "$project" --view face --light studio
done
```

Omit `--project` for the original actor. The views are `face`, `profile`,
`body`, `eye` and `hairline`. The lights are `studio`, `grazing`, `daylight`,
`interior` and `night`. Each run reports 96 samples and checks a return to
tick zero. When the directory is set, it also saves a receipt and frames
0, 12, 19, 42 and 68 together in a new subdirectory. Existing studies
are never overwritten.

- `native` samples at 3840 × 2160.
- `metal4` explicitly requests a 2880 × 1620 input with a Metal 4 MetalFX
  spatial resolve. This diagnostic refuses an unsupported or denied request.
- `adaptive` compares both tiers within this shot and defaults to native
  when the device gate, pressure, image or timing checks do not admit the
  optional tier. Inspect `comparison`, `widthByTick` and `reasons`. A supported
  scaler can still be slower or lose detail around the lids and hair.

See [ADR 0298](../adr/0298-character-uhd-studies.md) for the thresholds
and measurement limits. All modes use the existing serial scene renderer
and SDR output. Nothing is presented or enabled for other users.

### Generate a cast from a few choices

On a detailed pack, **New person** or Command-N samples a new face, build,
hair, age and coloring. Each click consumes the next positive actor ID
from **Cast**. Undo restores the previous edit and keeps the cursor on the
next ID. Use **Save As** for one edited character, then **Open** with its
matching pack available.

1. In **People**, choose an age range or enter two ages from 18 through
   80. Equal endpoints fix the age. The initial range is 20 to 65.
   Leave Family ID blank for unrelated people. Give relatives the same
   positive family ID and world seed. They inherit part of a common
   profile around the eyes, nose, jaw and lips. Each keeps individual
   proportions, asymmetry, age, build and hairstyle.
2. Choose a **Regional style** or set your own mix. The sample's fictional
   regions bias exposure, fabric hue and cut length. These are art choices
   for a game world. A region does not assign ancestry, skull shape, eye
   color or skin depth. **Reset** restores the initial population choices.
   Changes apply to future generations, leaving the current actor intact.
3. In **Cast**, set a world seed and first actor ID. Both fit in 20
   decimal digits within the unsigned 64-bit range. The seed may be zero.
   Choose **Preview 4** and page through portraits. Select one to apply
   it as one edit. A check marks your selection. A pencil means the
   live actor has changed since the preview. Use the camera controls
   and playback to inspect other angles, movement and garment fit.
4. Use the group menu below **Face**, **Body** or **Style** to refine
   a character. Click a padlock to retain a value, even zero. **Keep
   group** locks the panel together. A dash marks a partial lock. Locks
   override population choices during generation. Manual edits, templates
   and resets remain available. Neighbouring adjustments can affect a
   locked feature's appearance. Sculpted points always travel with the
   template.
5. **Export cast** resamples unlocked traits for the displayed 4, 8, 16
   or 32 IDs. Choose a parent folder. A new directory contains a JSON
   project and PNG per ID, plus a `cast.json` manifest with the recipe,
   template, locked keys, seed and preview hashes. Existing directories
   are never replaced. Use another parent folder to keep both versions.

The detailed editor has 86 controls plus 19 three-axis sculpt points.
Use **Features & relief** for eyelid opening and fold, cheek span, jaw
angle, bridge and tip widths, Cupid's bow, asymmetry and lip pressure.
For a more relaxed or a more tightly pressed mouth, move **Lip pressure**
left or right. This affects the resting contour under the smile.
**Chest & build** changes chest fullness, height and spacing separately from rib width,
abdomen, seat, arms and shoulders. **Age & skin** includes the iris
pattern and rim. **Eye finish** blends from the source eye at 0 to
the layered iris, cornea and sclera response at 100. Hue and lightness
stay in the color controls. **Hair & brows** lets you choose the original cut or
one of eight fitted styles. Try a close crop, swept back, high bun, long
layers, soft curls, side part, bob with fringe or rounded curls. Use the
other controls to adjust the cut and eyebrows. Brows have individual shade,
length, slope and fullness in addition to the face controls.

In the fitted wardrobe, part of the inner eye socket uses the body
skin chart. With the complexion response enabled, this surface estimates
how much sky the rim blocks and how much of the directional key enters
the opening. The estimate follows the posed normal and the original
socket depth. Check both sides of the face during a turn and a blink.
It leaves the globe, lids and local lamps alone. A poor globe fit or
an exposed gap still requires a geometry correction.

For new detailed characters, append `--restyle` after `--detail --wardrobe`
in the [wardrobe cook](#inspect-the-three-person-wardrobe) in a fresh
folder. This removes fixed hair occlusion from the skin atlas, provides
finer clumps in the existing hair texture and aligns each iris and
rotation pivot to the lid opening. It refines the curved surfaces
around the eyes and mouth, replaces the brow plane with individual
hairs, and refits the lash roots, shirt front and garment openings.
Existing packs remain readable but can
show the previous fringe's shadow or an open outer corner during a blink.
Keep the original packs for their saved projects. Run the people test
below on the new cook.

For filtered lashes, place `--lash-coverage` immediately after the
detailed model path. Pass the same option when you reopen the project.
The manifest records this session setting as `lashCoverage: true` when
enabled. A saved character has the same features with either rendering
choice. This option requires an ACL3 pack.

```sh
demo=.build/release/aegis-demo
"$demo" --character-lab "$CAST/F00.acl" --lash-coverage
```

Inspect each character in motion. The free swing of the arms allows
for wider hips on the edited builds. A recorded replay keeps its
original wrist targets. The population demonstration still reuses its
resident models. Generating 32 projects does not place 32 different
people in that scene.

The new controls use project V2 when present. The age control stores
the signed difference from 25. The hairstyle is an integer from 0
(original) to 8 (rounded curls) in menu order. Eye finish uses 0–100.
Other offsets remain in
−100…100. Zero offsets are omitted. Designs with only the original keys
still save as V1. A project records the result and its exact source.
Keep the manifest alongside a generated cast to retain the sampling
choices and actor IDs. Locks are local to the editing session.

For scripts, request 1–32 consecutive IDs. The optional --from project
must match the pack, outfit and digest. Use the keys from
[CharacterDesign.Trait](../../Samples/NativeWindow/CharacterDesign.swift)
for --keep, separated by commas without spaces. Missing locked values
are neutral. Without --from, the base starts neutral. Without --keep,
all supported controls vary. Sculpt edits are preserved either way.

```sh
demo=.build/release/aegis-demo
out=$(mktemp -d)
AEGIS_WEATHER_EVIDENCE_DIR="$out" "$demo" --character-lab-design-check "$CAST/F00.acl" --people 70403 17 4 --region coast --ages 30-57
p="$out/People-F00-70403-17/Actor-19.character.json"
AEGIS_WEATHER_EVIDENCE_DIR="$out" "$demo" --character-lab-design-check "$CAST/F00.acl" --people 70403 21 8 --family 72 --from "$p" --keep iris,hairstyle,dye
views=$(mktemp -d)
AEGIS_WEATHER_EVIDENCE_DIR="$views" "$demo" --character-lab-design-check "$CAST/F00.acl" --lash-coverage --project "$p"
python3 Scripts/test-character-people.py "$demo" "$CAST"
python3 Scripts/test-character-cast.py "$demo" "$CAST"
```

Inspect the saved project from the front, side and three-quarter
angles. For extended designs the check also saves eye and hairline
close-ups, open and closed lids, four lighting setups, a side view
of the dressed figure and a return to the original camera. The images
come from the native renderer offscreen.

The named regions are mixed, coast, highlands, inland, city and custom.
Use --exposure, --palette and --length for signed biases from −100 to
100. For a reproducible result, keep the same recipe, locks, project,
wardrobe, generator version and ID range. The sampler compares facial
structure before varying color or clothes and rejects overly similar
results after locks on both the controls and the fitted skin. Keep
different IDs for different people across base models. Reusing a seed
and ID deliberately repeats the same underlying choices. Use the same
seed and family ID with **different** actor IDs for relatives.
Unlock more facial features or change the seed if a group cannot fit.
[ADR 0297](../adr/0297-editable-populations.md) describes
the limits of the comparison. There is no global database of previous
casts or guarantee of perceptual uniqueness.

[Cast V1](../adr/0296-character-cast.md) stays available with --cast in
place of --people. Omit the population options and use the original
controls only. Lighter ACL2 models retain the earlier editor and sampler.

### Recreate an editable face

See [ADR 0275](../adr/0275-character-variation.md) for the sampling and
versioning rules.

**New face** varies 41 facial controls on detailed packs and 32 on
earlier packs. It preserves locks and the selected family recipe.
The jaw and cheeks share a profile.
Eye, nose, ear and lip adjustments use separate groups. The button preserves
sculpt points, body, hair and pigment edits. Use Undo to recover the previous
shape. Save the result as a project to keep hand edits.

For a repeatable V1 starting point, give the lab a world seed and a stable
nonzero actor number. Both take 1–20 decimal digits in the unsigned
64-bit range. Use a fresh local output folder for each design.

```sh
demo=.build/release/aegis-demo
out=$(mktemp -d)
AEGIS_WEATHER_EVIDENCE_DIR="$out" "$demo" --character-lab-design-check "$CAST/F00.acl" --generate 70403 17
AEGIS_WEATHER_EVIDENCE_DIR="$out" "$demo" --character-lab-design-check "$CAST/F00.acl" --project "$out/generated.character.json"
```

Generation writes only the project and reports the preview digest. It refuses
to overwrite an existing file. The second command renders the saved settings
in a fresh process. Check that the PNG digests match. To edit, open the same
pack in Character Lab and open the project. Matching wardrobes use the same
controls, with separate pack digests. The seed alone cannot reproduce an
edited project or a change to the underlying mesh.

Games can use [CharacterVariation](../../Sources/Core/CharacterVariation.swift)
with their own authored profiles. V1 accepts 1–128 controls, each with a
unique case-sensitive key (1–48 ASCII letters, digits, dots, underscores or
hyphens). Give each group a positive UInt32 number and each member the same
number of centers (1–32). The integer spread must keep every center within
−100...100 even at its extremes. Use zero spread for coupled values that
must stay exact.

```swift
let jaw = CharacterVariation.Control(key: "jaw", group: 1, centers: [-30, 15, 48], spread: 10)
let cheek = CharacterVariation.Control(key: "cheek", group: 1, centers: [40, 0, -12], spread: 8)
if let jaw, let cheek, let profile = CharacterVariation(controls: [jaw, cheek]),
   let settings = profile.offsets(seed: 70403, actorID: 17), let width = settings["jaw"] {
    // Map the signed values to this character's fitted controls.
    print(width)
}
```

Each aligned block of N IDs uses each of a group's N columns once, in a
seeded order. Signed detail varies per key. Adding a control or loading
actors in another order leaves existing values unchanged. Keep the key,
seed, stable ID and calibration version across reloads. Reserve new versions
for changes to the columns, spreads or group assignments. Actors can share
the same settings, and different settings can look alike. Check each base
for lid and mouth contact, deformation and silhouette in motion. This
operation samples controls once per design. It does not produce assets,
validate likeness or increase the number of simultaneously active actors.

### Rowan master

The Blender authoring helper accepts the trusted detailed F00 wardrobe
pair. Keep the original templates separate from the output. Run from the
repository root with a new project path and an empty pack destination.

```sh
blender -b --factory-startup --disable-autoexec -t 2 --python-exit-code 1 \
  -P Scripts/master-human.py -- make "$TEMPLATES" "$PROJECT"
blender -b --factory-startup --disable-autoexec -t 2 "$PROJECT" \
  --python-exit-code 1 -P Scripts/master-human.py -- export "$TEMPLATES" "$OUTPUT"
```

The shared rest chain drives two alternative clothed models. Fitted shapes
adjust facial planes, torso and hair. The exporter supports those authored
shape weights across the relevant parts, preserving template topology,
UVs and influences. Keep shared weights consistent across seams.
It does not support arbitrary mesh edits, new joints or material rebakes.
ACL3 scalp strips have 17 pairs per strip and share the brow texture.
The shorter brow strands remain bound to the brow during wind and head turns.

The 96-tick motion study includes eye leads, two blinks, an asymmetric
smile, stance-side pelvis shift, wrist follow-through and settling.
The conversation take uses delayed hair, fabric and hand movement.
These are authored curves. Finger articulation, mouth interiors, recorded
performances, continuous cloth collision and measured likeness remain open.

The supplied alternate pairs a short haircut with a second outfit. To fit
the cut from a full unmodified ACL3 wardrobe, run Blender in background
mode with `-P Scripts/master-hair.py -- "$WARDROBE" "$TEMPLATES"` before
making the master. Supply the primary F00.acl unchanged alongside that
generated alternate. The master cook adds iris pigment in the original
eye chart. All four example projects use F00 or its alternate. The other
two adult bases remain available as independent scene partners.

## Fitted portraits

The native conversation uses [PortraitActing](../../Sources/Core/PortraitActing.swift)
at 24 ticks per second with authored blinks and `gazeResponse: .eased`.
The original initializer uses `.speedLimited`. Both limit the commanded
eyeline to 7.1 radians per second. The optional response applies critical
damping with a natural angular frequency of 120 radians per second.
It preserves velocity on a change of speaker, including brief reversals.
A reversal may continue briefly in the previous direction. Call `reset()`
for a new take. Each simulation tick uses at most five fixed substeps
and advances the blink, head, torso and speech layers only once.
An invalid cadence or input consumes no tick. The caller still selects
targets, supplies the speech cursor and decides when to cut.

The lab keeps the ACL fit and centimetre convention.
The engine also accepts a separately fitted actor
in metres through the experimental
[PortraitRig](../../Sources/Render/PortraitRig.swift) overload. No ACL
conversion or file-format change happens automatically.

1. Measure a neutral head with +Y up and +Z forward. Supply the two eye
   centres in increasing X order and the centre of the lip seam. The mesh
   needs real openings and independent lid and lip edges. Use
   `PortraitAnatomy.fitEye` once on the globe and pigment cap. The eye
   finish reads a centred circular iris image. Use a consistent rigid
   head attachment for both eyes, the facial surface and the mouth.
2. Preserve the original UVs and include every split vertex when fitting
   seams. Use `SkinBinding.anchoring` for a measured neck transition,
   `redirecting` for selected stray influences and `stitched` for explicit
   seam pairs. For a wrist on a shared body mesh, pass only the forearm
   transition vertices to `anchoring(to:from:along:transitionMetres:at:)`.
   Leave the articulated fingers outside the selection. These calls return
   new bindings and can reject the fit. `SkinContour` accepts one to 32
   local controls. It cannot repair a missing panel or certify clearance.
3. Optional `lidSurface`, `lashSurface` and `mouthSurface` meshes need
   separate part IDs and matching region tags. Bind them to the head in
   the same rest frame. The mouth palette has four equal horizontal bands
   from low to high V for cavity, gum, enamel and tongue. The upper margin
   occupies the lower half of the lid chart. Use a constant opaque fiber
   texture for generated lashes. Use `.fineDetail` explicitly for fine
   parts at ingestion and in the rig. Standard triangle checks remain the
   default. An authored root line, fitted cards and a
   [comb chart](#combing-a-fitted-portrait) are optional.
4. Build `SceneSnapshotRenderer` with the same skeleton on all parts.
   Include one nonmetallic textured material per portrait part, without
   authored tangents. Assign `.complexion` to skin, mouth and lid margin,
   `.eye` to both ocular surfaces and `.fiber` to brows, lashes, scalp
   and garments. A face atlas takes square straight-alpha sRGB pigment up
   to 2048² and a linear detail map with increasing-UV normal XY and
   roughness in alpha. Optional thickness uses tenths of a millimetre per
   detail texel. Zero means opaque. Both mip chains count toward admission.
   Add [pose corrections and crease masks](pose-correctives.md#using-a-fitted-portrait)
   only after the final part and seam layout is fixed.
5. Step the actor on consecutive fixed ticks at 24–120 Hz. Use the
   existing PCM-aligned facial sample, the selected attention target and
   the caller's measured focus distance. Apply additive head and torso
   offsets once. Reset the driver on a seek and replay the desired history.
   Advance `CharacterSurfaceState` with exposure to weather, shelter,
   exertion and soil. Pass that state on each update where it should persist.
6. Call `applyPortrait` between completed frames, before encoding the
   common multipart pose. To drive corrective shapes, supply that pose
   with the `skeletonPose:` argument. The expression-only call clears
   previous corrections. Omitting a contour removes only that contour.
   A refused edit retains the previous state. For a
   [secondary guide](secondary-surface.md#driving-a-linear-skin),
   use linear deformation. For rigid joints with limited relative twist,
   `.rigidDualQuaternion` is an optional volume-preserving blend. It rejects
   scale. Test extreme poses separately because relative rotations crossing
   180° can reverse the selected arc.
7. For a close inspection, check `canResolvePortrait` and optionally call
   `encodePortraitResolve` once after the last actor. Budget both target
   sizes and the extra draw separately. Supply independent tracked sRGB
   textures. The destination limit is 1280 × 1792 or 1920 × 1080. Retain
   the ordinary single-sample path if this pass is unavailable.
   `encodePortraitResolve(source:destination:filter:frame:)` also accepts
   `.gaussian` for an opt-in reduction of flicker on thin features.
   Its four bilinear taps apply the weights `[1, 7, 7, 1] / 16` on each
   axis in linear light. The filter clamps at the image edge. It trades
   a small amount of fine contrast for smoother movement, with one draw
   and the same attachments as the default `.box` filter. Use a single
   setting across the shot. Neither filter reads history or reconstructs
   features missed by the original samples.

### Shading a fitted face

The fitted `.face` and `.exposedSkin` paths estimate the single-scattering
return from a dielectric illuminated by the sky. The substrate and thin
surface film use their own normals and roughness. The fit covers perceptual
roughness from 0.275 to 0.91 and a normal-incidence reflectance of 0.04.
The sky gradient retains the existing direction filter. This approximation
does not integrate a general environment map. With no fit, the original
complexion material keeps its grazing response.

Fine structure follows the neutral mesh. Keep consistent normals on
both sides of a split if the surface is smooth. The shader blends three
projections with the bind normal and fades the grain as the projected
footprint grows. The lip border and expression lines use the supplied
eye spacing and mouth location. Inspect them in motion at the intended
camera distances, including small instances.

For a local fold such as an ear or the underside of a jaw, optionally call
[`bakingSkinVisibility(for:radiusMetres:strength:maximumPairs:)`](../../Sources/Render/PortraitSkinVisibility.swift)
on the rig before creating the renderer. Pass one to four distinct
`.face` or `.exposedSkin` partitions in their final neutral configuration.
This setup operation projects nearby triangles as disks. Its work limit
is total vertex count times total triangle count with a hard cap of
128 million pairs. Choose a smaller budget for smaller meshes. The radius
is 1 to 100 mm and strength is 0 to 1. A rejected bake returns `nil`.
A successful one replaces the prior selection. Keep the original rig
available for the unshaded fallback.

The result stores one byte per vertex plus references to the neutral
geometry. Renderer creation checks the part IDs, vertices and indices.
By default, coverage occupies the spare fourth texture coordinate in
the existing bind buffer and attenuates indirect lighting only. Use it
for surfaces that remain close as the character moves. It cannot track a
moving collar, a hand approaching the face or changing contact between
actors. Keep the posed skin shadow and scene blockers for direct lighting.

For a recessed fold that also leaks light from nearby lamps, call
[`usingSkinVisibilityForLocalLights(true)`](../../Sources/Render/PortraitSkinVisibility.swift)
on the baked rig before creating the renderer. An unbaked rig refuses
the request. The estimate uses the signed coverage lane for every
baked partition. It reduces the direct contribution of point and spot
lights near the local horizon, using the posed surface normal before
fine detail. Grazing highlights fade below the estimated horizon.
A wider transition lets a limited diffuse response through. This
cannot add light above the original surface response. The directional
key and sky settings are unchanged. Passing `false` removes the
effect. Baking again resets it.

The approximation treats the obstruction as a uniform band around the
surface. It cannot distinguish the open and closed sides of a one-sided
crease. Check the lit and shaded profiles as the actor turns, especially
where an open surface needs a grazing reflection. Keep the default for
surfaces where that assumption fails.

### Fitting the eye margins

Keep the corneal chart centred and author its colour in sRGB. The fitted
shader retains that pigment under the film. The pigment bands follow
pupil dilation. The reflected patch follows the directional light and
respects scene blockers. Its shape approximates a source around the key.

To focus a directional light through a fitted cornea, call
[`fittingIris(apexDepthMetres:)`](../../Sources/Render/PortraitRig.swift)
on the rig before creating the renderer. Measure the common distance from
the corneal apex to the iris plane in neutral metres. A depth of 3.5 mm
fits an iris radius of 6 mm. The supported range is 45–65% of iris
radius. Use the returned rig for both eye parts. A failed fit returns
`nil` and leaves the original available. Supplying a nil depth restores
the default.

Only the directional key uses this path. A parabolic cap meets the plane
at 1.25 iris radii. Four bounded iterations find the entry point. The
projected area and change in the cross-section of the refracted rays
set the diffuse intensity, capped at three times the key. Lashes, the
posed shadow and other blockers still control the light. The reflected
patch stays on the outer film. The shader fades to opaque shading at a
distance and near grazing incidence. The model assumes a rigid, uniformly
scaled globe. It omits internal reflections and transport through the
sclera. Compare each fitting through a blink, a gaze change and a moving
side light with both eyes in view.

For an opening with recessed lash roots, call
[`fittingLids`](../../Sources/Core/PortraitAnatomy.swift) before generating
the strips and constructing the rig. Provide nine evenly spaced depth
offsets per eye from nasal to temporal. Each triple gives +Z displacement
in metres for the open upper rim, open lower rim and shared closed rim.
Measure from the uncorrected strip to the posed skin at each station
using the strip's U coordinate from 0 to 1. Keep
both open values equal at the two corners. Values range from zero to
3 mm with at most 1.6 mm between adjacent samples per channel. The
optional medial fold rises up to 2.5 mm from the lower margin, limited
by the opening. The face and the rotating globe stay independent.

For a wet line that looks cylindrical at dialogue distance, call
[`fittingTearLine(heightMetres:radiusMetres:)`](../../Sources/Core/PortraitAnatomy.swift)
on the anatomy before creating the strips. Measure the vertical span
and the radius of the concave surface independently. Supply both in
metres. The supported heights are 0.24–0.36 mm and radii 0.30–0.65 mm.
A starting fit is 0.00028 and 0.00036. Invalid pairs return `nil`.
Two zeros restore the rounded section.

The fit reuses the eight rows of the lower strip, keeps the top contact
point and blends back to the original geometry near the inner fold,
outer corner and full blink. The upper strip and lash anchors do not
move. Inspect the reflected light through a gaze change and interrupted
blink under a moving key. Recheck root contact against the authored
lids. This approximates a wet surface with an opaque, lit margin.
It does not simulate flowing tears or change the corner anatomy.

Use the returned anatomy for both the rig and the generated meshes.
[`fitLash`](../../Sources/Core/PortraitLashes.swift) can also refit a guide
from an authored ribbon. Supply its neutral root, the fractional station
from root to tip and the edge on either side along X. It selects the
nearest supported lid in Y and Z and replaces the ribbon shape and UVs.
Only roots within 3 mm in Y and 4 mm in Z qualify. The supported bed
avoids the corners. Express X from the eye centre toward the temple
in units of half the lid width. With `s` equal to the smaller of one and
`0.92 * min(0.958, 0.96 * globeRadius/lidHalfWidth) / 0.87`, the range
is `-0.79*s ..< 0.87*s`. Keep the same root for every station.
Reject the whole ribbon if any station fails. Bind these
vertices to the head and tag the part `.eyelashes`. Keep brows in a
separate `.browAndLashes` part. Check root coverage, blink closure,
lateral gaze and a side view in both lighting and shadow. The rig
cannot infer skin clearance from the guide or guarantee visibility.

### Fitting the oral assembly

Start with the ordinary [mouth surfaces](../../Sources/Core/PortraitMouth.swift)
and the measured lip seam. Keep the three parts in the head's bind frame.
If the enamel crosses the inner lip, measure the clearance needed along
−Z at the centre and at the sides. Pass the same measurements for the two
arches and tongue. For example, a head with a 22 mm half-width might need
3 mm of central setback and another 2 mm toward the sides.

```swift
let upper = anatomy.mouthSurface(.upperTeeth, material: palette,
                                insetMetres: 0.003, additionalSideInsetMetres: 0.002)
```

The first measurement translates the whole assembly. The second varies
with the square of lateral distance divided by squared mouth half-width.
At one half-width the example gives 5 mm of total setback. The bounds are
0–22% and 0–16% of half-width respectively. Omitting both uses zero extra
setback. Keep the seam, head and jaw hinge in place. Rebuild the three
parts together if the fit changes. A rejected fit returns `nil`.

The generated meshes spend more samples near each biting edge and keep
adjacent teeth separate. The fitted material shades the rolled edges and
filters fine ridges with distance. Lip pressure precedes tension on the
inner rim. This model does not solve collisions. Check the actual posed
triangles against the lining, especially during an interrupted closure.
Also compare with the interior hidden to spot a visible gap in a sealed
mouth. Include the full jaw and tongue range, oblique views and a return
to neutral.

### Timing speech on a fitted face

Use the [facial track](../../Sources/Core/FacialPerformance.swift) with a
caller-owned PCM frame cursor. Raw `Viseme(tick:jaw:round:)` keys leave
lip contact and tongue placement to the rig. The six
[articulation presets](../../Sources/Core/HumanPerformance.swift) add
explicit pressure, lower-lip tuck, lateral stretch and tongue lift. To
author these four controls directly, pass a `LipShape` to the viseme
initializer. Each value must be in 0–1. A bilabial closure and a resting
mouth now have different pressure even at the same jaw angle.

```swift
let keys: [FacialPerformance.Viseme] = [
    .init(tick: 0, articulation: .bilabial),
    .init(tick: 4, articulation: .openVowel),
    .init(tick: 8, articulation: .labiodental),
    .init(tick: 12, articulation: .rest)
]
let track = FacialPerformance(expressions: [], visemes: keys, maximumKeys: 4)
let sample = track?.sample(audioFrame: 4_000, sampleRate: 48_000,
                           ticksPerSecond: 24, anticipationFrames: 1_920)
```

The optional lead is bounded to 80 ms and a quarter of the current
interval. The lead eases out at both keys. Jaw, pressure, gaze and
expression stay on the authored clock. Use `articulation` in 0–1 to
ease out before a planned interruption and back in after resuming. A
direct switch to `speaking: false` clears mouth controls immediately.
`PortraitActing` blends the rig fallback across mixed raw and authored
keys. Pass its expression to `applyPortrait` without layering jaw motion
a second time. Speech recognition and phoneme alignment remain outside
the engine. Inspect closures, the lower lip against the incisors and
the rear mouth wall from both the front and side on each new fit.

### Refining a local skin patch

Apply [`SkinBinding.refiningPatch`](../../Sources/Core/SkinPatch.swift)
to a measured patch before authoring corrective deltas. Select both
endpoints of each edge to consider. The existing
[triangle plan](../../Sources/Core/TriangleRefinement.swift) identifies
shared edges with two opposite uses. Refinement skips boundaries, exact
position pairs reused across charts and unequal joint rows. The adjacent
face normals need a dot product above 0.5 and the two vertex normals need
a dot product above 0.25. The input must have no tangents.

The fit appends at most 256 vertices, preserving the original vertex
indices, UVs, skin rows and material assignments. Triangle indices and
submesh ranges change. At strength zero new samples are linear midpoints.
Increasing strength up to one moves them toward the two local tangent
planes, capped at 0–2 mm from the stored linear midpoint. Existing mesh limits
still apply. A fold, empty result, invalid input or budget denial returns
`nil`. Keep the original binding as the fallback. A smooth neutral patch
can still self-intersect after animation. Inspect all authored extremes,
especially the upper and lower lip seams at closure.

### Rounding a curve across mesh parts

Use [`SkinBinding.refiningCurves`](../../Sources/Core/SkinPatch.swift)
when the silhouette crosses a UV split or an asset partition. Work on
the neutral rig before fitting indexed correctives or binding groom
samples. The caller identifies all participating parts, including
unselected neighbours at the join.

```swift
let fitted = SkinBinding.refiningCurves(
    in: [(left, leftSelection), (right, rightSelection)],
    maximumInsertionsPerPart: 48, maximumLiftMetres: 0.0005, strength: 1
) ?? [left, right]
```

Supply one to four bindings on the same ordered skeleton of at most
256 joints. They must have no tangents. Select both endpoints on both
sides. Each position pair must have exactly two faces with opposite
edge directions across the supplied parts. The face and vertex normal
tests above still apply. Positions and normals must match exactly
across copies and all four skin rows must match. A split shares the
new position, normal and skin row. Each side interpolates its own UV.

The fitter tries the largest cubic midpoint deviations first. It
reserves space on both sides or skips that edge. Select 1–256 new
vertices per part, a lift cap of 0–2 mm per pass and strength from zero
(linear split) to one (cubic midpoint). The default triangle checks
remain in effect. A trusted fit for an existing fine-detail binding
must opt in again with `trianglePolicy: .fineDetail`.

The result preserves input order. If no edge fits, a child reverses
direction or validation fails, keep all original parts together.
A second pass needs a fresh selection and budget. Check the result in
profile, under rotation and at expression extremes. Matching weights
cannot keep a seam closed if later targets move its sides differently.
See [the design decision](../adr/0277-curved-skin-joins.md).

### Combing a fitted portrait

Build a [PortraitGroom](../../Sources/Render/PortraitGroom.swift) on the
final neutral binding of each `.hair` partition. Assign one sample to
every vertex in order, including seam copies. Use `.scalp` for the bed,
`.lock` for a section such as a braid, and `.ribbon` for a narrow card.
Every triangle needs a single treatment. Split vertices at transitions
and chart seams. The renderer checks the vertex and index arrays again
at admission. A change of skeleton weights alone does not move a line
on the neutral geometry, but needs a fresh motion check.

Supply both coordinates in metres within −2 to 2. A line of constant
`acrossMetres` follows the shaft. Increase `alongMetres` down the shaft.
For a straight 0.22 mm wide, 15 mm long card with normalised UVs, one
choice is `(u * 0.00022, v * 0.015)`. This card needs explicit
`.fineDetail` at ingestion and editing. Offset the first coordinate per
lock to vary the pattern. Keep the original pigment and opacity UVs.
A flat across coordinate loses the directional highlight. Check the
direction from both sides of the part under a moving key.

Call `rig.fittingGroom(charts, rootTransmission: transmission)` once with
every hair part keyed by its scene ID. Pass `nil` for the existing skin
finish. To shade the forehead under a measured
[hairline](../../Sources/Core/HairlineGuide.swift), supply the fraction of
linear RGB light transmitted to the skin under the roots. Each channel
must be in 0–1. Both sides fade near the last 14 mm of a guide and
the outer 6 mm of its 20 mm search radius. A short guide or coarse
mesh can therefore lose coverage. Test both temples. Keep the
original rig for fallback if the fit fails. The chart reuses the neutral
vertex stream and adds no draw or per-frame search. It steers highlights
and the wet response. It cannot grow fibres, fix a detached cap, or
supply missing motion.

#### Where the cap meets the skin

The edge of a solid hair cap can be several millimetres inside the
head. For a temple with intersecting surfaces, prepare ordered
[sections](../../Sources/Core/HairlineSection.swift) through the two
neutral surfaces. Point an approximate `HairlineGuide.Root` from the
bare side into the hair. Supply the outward unit normal of the head at
that section. The two directions must be perpendicular to within 0.01
in normalized dot product. Use the same local coordinates in metres.

```swift
guard let roots = HairlineGuide.crossingRoots(
    at: sections, skin: skinMeshes, cap: solidCapMeshes,
    radiusMetres: 0.018, maximumTriangleTests: 300_000
), let line = HairlineGuide(roots: roots) else { return previousFit }
```

Supply 2–96 sections and 1–16 meshes on each side. Exclude outer
ribbons, lashes and separate ornaments. The search square extends
1–50 mm each way from the approximate root. For each section the fitter
checks the frontmost intersection in the supplied outward direction and
requires skin in front before it and hair in front after it. Keep at least
0.25 mm of continuous surface on each side. Tangent or coplanar
sections, disjoint material, ambiguity and excess work can reject the
fit. Use measured roots for overhangs and caps that never enter the skin.

Budget the sum of the two triangle counts times the section count.
The hard ceiling is 4,000,000 triangle tests. Each cut also has a limit
of 128 line segments per surface and 32 candidate intersections including
coincident edge hits. Run once during setup. Keep the prior guide on
failure. Join the returned roots with the authored fringe and check the
resulting guide, end fades and coverage on the ear. The tinted treatment
uses two overlapping angular projections to retain fine strokes at the
temples and nape. Check a slow camera turn and a close blink before
accepting a fit. Moving the neutral mesh requires a fresh fit.

### Fitting a rounded lock

Use [FiberLock](../../Sources/Core/FiberLock.swift) at bind time for a
long section of hair, including one strand of a plait. Supply 2–256
stations in root-to-tip order, a unit vector to orient the first seam,
6–24 sides and one material. Centres are in metres within ±10 per axis.
Radius must be 0.1–30 mm, adjacent spacing 0.05–80 mm, and each turn
less than 90 degrees. Avoid a root vector parallel to the path. Start
with gentle bends and check tighter radii against the inside of each
turn. The fit rejects locally reversed triangles. The ends are open.
Place them under another surface or supply a separate finish.

The product must fit one `SceneMesh`. For N stations and S sides it
uses N × (S + 1) vertices and 6 × (N − 1) × S indices. Use the standard
triangle policy unless the asset has an explicit fine-detail contract.
A normal map requests tangents for a generic mesh. A fitted portrait
instead requires a textured, nonmetallic metallic–roughness material
without maps for the factors or normals, and vertices without tangents.

Use `bound(to:influences:)` for one skin weight row per station.
For a card sampled with [FiberCard](../../Sources/Core/FiberCard.swift),
`surface(at:around:)` gives a point and normal on the actual polygon
rim at U in 0–1. Use the same deformation and skin weights at the root.
Cards have their own limits, including 2–64 stations, 0.05–80 mm
spacing and centres within ±10 m per axis. A rim can exceed that bound
even when the lock centre is valid. Subsample or split long cards and
check each fit. U runs once around a ring. V is centreline distance
divided by `lengthMetres`. A groom can use V × length for its along
coordinate. Offset or split charts to stay within ±2 m.

On a regular strip, call `chart.followingLockEdges()` before fitting
the groom. It follows the posed centre direction through bends to avoid
a separate specular step at every ring. Every `.lock` triangle needs
one edge whose endpoints have exactly the same across coordinate and
different along coordinates. Each lock vertex must have one or two
such neighbours, at most one in each direction. Chords between the
neighbours must span at least 0.01 mm. At an end use the vertex itself
for the absent neighbour. Within each triangle, all three chord
directions must be less than 90 degrees apart. Include seam copies.
Split along the length of a guide where possible. A cut across a guide
uses a one-sided end direction on each part and may show a lighting seam.

The opt-in fit makes two passes over the triangles at bind time.
It uses four bytes per chart vertex for the two indices. It reuses bind and
varying lanes, reading two posed positions per lock vertex. When the
chord collapses or directions cancel under motion, the directional
highlight fades, leaving the diffuse response. If the chart
fails admission, the original chart retains triangle-based highlights.
Keep a fallback binding. Check intersections between locks, distant
rings, card edges and clothing after posing. The fit checks local
geometry only and adds no solver or per-frame mesh generation.

### Fitting a garment edge

Use [relaxingBoundary](../../Sources/Core/SkinBoundary.swift) at bind time
before stitching a collar, cuff or hem to an adjacent part. Supply 4–256
ordered vertex indices around an open rim, omitting the repeated end.
Optionally select one to three interior loops in order from the edge.
Each needs the same number of stations and a continuous strip of triangles
to the preceding loop. Loop direction and starting index are independent.
Exact position matches on the part move together, including UV splits.
Active joint lanes and weights must agree for every copy of a station.

Set 1–8 smoothing iterations and a strength in 0–1. The caller's total
displacement limit can be at most 25 mm. The fit rejects broken fans,
folded triangles and invalid final geometry. It preserves the authored
shading frames, so inspect the lighting after fitting. Check the maximum
gap under animation across both sides of each stitched seam. A bind-time
fit cannot check a posed intersection or generate missing cloth.

### Smoothing a folded facing without moving a stitched edge

When the garment edge already matches the skin, keep that loop pinned.
Call [smoothingFacing](../../Sources/Core/SkinBoundary.swift) on the same
binding with the rim and one to three adjacent interior loops. Use the
same strip and travel limits as above. The axis is in bind coordinates.
For instance, a vertical axis evens a hem without drawing its sides
together. The travel budget covers all passes of this operation. If you
also relax the rim, check total travel against your unedited asset.

With `acrossFold` at zero, only the two neighbours along each loop
contribute. Raising it towards one blends in the mean over all neighbours
of the station, including the fixed rim and the outside of the patch.
Each pass proposes three quarters of the difference in height. The fit
clips motion before a triangle turns over. All displacements are parallel
so each triangle's oriented area projected onto its original plane is
linear in the displacements. The solver reserves 32% and checks that
more than 30% remains after conversion to stored positions. The order
of the original mesh resolves simultaneous constraints. Reordering mesh
vertices can change a constrained solution.

Use `stationWeights` to pin a simulated particle or protect an area
that buckles under a particular pose. Give one vertex index per lining
station and a factor from zero (original) to one (fully fitted). The
factor applies after the solve to all exact copies of the station.
Omitted stations take the full displacement. Conflicting or repeated
assignments to one station fail, as does a blend that flattens a face.

The selected triangle policy applies to the input and output meshes.
Keep the original binding on rejection. The fit preserves the authored
normals, texture charts, weights and topology. It does no work during
playback and cannot diagnose intersections with neighbouring layers.
Review the result from the side as well as head on and check clearance
through the intended motion.

### Keeping a free arm clear of clothing

A hand can land correctly on a rail while the other forearm passes
through the waist. Check the free arm **after** sampling the pose,
adjusting for the terrain and fitting intentional contacts. Use
[`SkeletalClearance`](../../Sources/Core/SkeletalClearance.swift)
on a rigid [body](../../Sources/Core/SkeletalBody.swift) in metres.
At binding time choose a pivot with a parent and measure two sets of
1–16 spheres. The first set follows the pivot and its descendants.
The obstacles must be on other joints under the same skeleton root.
Use stable joint IDs and joint-local centres. Include the thick part
of the forearm between the wrist and elbow. Test different clothing
and body shapes separately.

```swift
let sweep = SkeletalClearance(body: body, pivotJointID: shoulder,
                              moving: forearmAndHand, obstacles: outfit)
let adjustment = sweep?.fit(pose, axis: outwardAxis,
                            maximumRadians: holding ? 0 : 0.35,
                            clearanceMetres: 0.002)
```

Choose a unit axis in skeleton space for the current pose. The positive
rotation should move the arm outward. Use a maximum in 0…π/2 radians,
a surface gap in 0…1 m and radii in 0.1 mm…2 m. Components of sphere
centres and nonroot bone translations must be within ±10 m. This local
fit removes the common root translation before composing offsets.

A clear pose passes through unchanged. A correction changes only the
pivot's local rotation. A zero budget protects a grip and still tests
the pose. Invalid inputs, a blocked sweep, failure to represent a
tight gap or a joint limit violation return `nil`. Keep a known safe
pose for that case. A single tangent point between blocked arcs can be
missed. After blending or adjusting a second joint, check all affected
contacts and gaps again. Check the actual skinned meshes through motion.
The result covers only the specified spheres at the returned pose.
See [the solver tests](../../Tests/Unit/SkeletalClearanceTests.swift)
for rotated parents, lock failures and retry.

For regression checks run the following from the repository root.

```sh
swift test -j 2 --filter 'Articulation|FacialPerformance|Portrait|SkinPatch|SkinAttachment|SkinSeam|SkeletalStance|SkeletalClearance|CharacterSurface|SecondarySurface'
python3 Scripts/test-character-scenarios.py .build/release/aegis-demo "$CAST"
```

The second command checks the existing three-person cast with both
wardrobes. Inspect new fits separately at rest, on a full blink, during a
lateral glance, with the lips sealed and during speech. Compare all of
those views with the globe or oral interior hidden to detect leaks.
Check backlighting with and without thickness and vary the key across
the eyes. A deterministic offscreen readback does not establish natural
acting, display timing or a production character. See
[ADR 0274](../adr/0274-fitted-portrait.md) for the boundary.
