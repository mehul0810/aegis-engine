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
| Up or Down | Cycle available subjects in the current directory |
| Left or Right | Orbit the camera |
| P | Switch between full body and portrait |
| H | Follow the hand or return to the previous framing |
| E, G or F | Inspect the eye, hairline or fingertips on a detailed model. Press the same key to return |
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
| `anatomy` | Knee and hip flexion with a 70 kg authored segment profile | Independent measurements, coupled limits and reference-based volume |
| `movement` | Walk, brief unsupported phase, two 12 cm steps, 45° turn, 90 indexed samples | Capture library, general terrain adaptation and dynamic balance |
| `interaction` | Two-link reach, 33-tick palm hold and release on a 30 mm rail | Finger closure, load transfer, attachment and other props |
| `recovery` | Negative support margin, corrective steps and a stable final stance | Impacts, falls, active ragdolls and get-up transitions |
| `conversation` | Three roles, deterministic attention, gesture, gaze, blink and silent visemes | Recorded speech synchronization and independent acting review |
| `environment` | Wetness, haze, pinned guide response and a bounded arm corrective | Garment layering, dynamic body collision and wind calibration |
| `population` | 4, 16, 32 or 64 serial submissions with shared fits and interpolated pose cadence | Per-person visibility proof, geometry LOD, crowd AI and budgets |
| `replay` | Fade interrupted at tick 34, rejection before restore and exact local state | Game-wide saves, world persistence and cross-device replay |
| `sustained` | 1–60 cycles of 96 serial offscreen frames with thermal state sampled at both ends | Interactive presentation, thermal soak and sustained device qualification |

Except for the portrait, these checks render at 1920 × 1080. Pixel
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
