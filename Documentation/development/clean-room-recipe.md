# Generate and change a headless driving game

A developer or coding agent can create a separate SwiftPM package, drive to
a marker, move the destination and replay the result. Both engine-owned recipes use `AegisCore` and `AegisAssets`.
The regional package also links `AegisPlatform` and `AegisMetal`. It needs macOS 14 or later, Python 3.9+
and a compatible Swift 6 toolchain. SwiftPM needs the pinned repositories in
its cache or network access to resolve them. No gateway or model service runs.

## Reproduce the task

From the AEGIS checkout, build the trusted authoring tool. Work in a fresh
parent directory that you control. The example leaves the two complete
projects in that directory for inspection.

```sh
(
set -eu
engine="$PWD"
swift build -c release -j 2 --product aegis-scene
cli="$(swift build -c release --show-bin-path)/aegis-scene"
work="$(mktemp -d)"
cd "$work"
python3 "$engine/Scripts/create-clean-room-game.py" Drive --scene-cli "$cli" \
  --recipe "$(cat "$engine/Examples/CleanRoomGame/Recipe/drive.json")"
python3 "$engine/Scripts/create-clean-room-game.py" Drive --verify --scene-cli "$cli" \
  --recipe "$(cat "$engine/Examples/CleanRoomGame/Recipe/drive.json")"
"$cli" validate Drive/Sources/CleanRoomGame/scene.json --assets Drive/assets.json --format json
swift run --package-path Drive --force-resolved-versions -c release -j 2 CleanRoomGame
python3 "$engine/Scripts/create-clean-room-game.py" Near --scene-cli "$cli" \
  --recipe '{"schemaVersion":1,"goalZMeters":-12}'
python3 "$engine/Scripts/create-clean-room-game.py" Near --verify --scene-cli "$cli" \
  --recipe '{"schemaVersion":1,"goalZMeters":-12}'
swift run --package-path Near --force-resolved-versions -c release -j 2 CleanRoomGame
)
```

The version 1 brief is “enter the vehicle, drive down the lane and reach a
marker at a specified Z coordinate”. The caller maps that objective to strict
JSON. The two required keys are integer `schemaVersion` equal to 1 and integer
`goalZMeters` from −22 to −9. The 512-byte limit, lane and destination range
belong to this example. The generated `drive.json` records the input.
To change it, regenerate under a new name. Editing that copy in place cannot
alter the packaged scene.

The generator reuses [the scene tool](scene-document.md) to move instance
3, entity 7, mesh 9 in the example scene. It validates the base and edited
scene against the catalog. The fixed mesh mapping and the local offset
relative to the view origin are checked again at launch. The game consumes
the marker as its goal, walks 45 steps, holds interact for 12 steps and drives
for 360 steps. The JSON result reports the first arrival, driving state and
goal. Both drives should finish all 417 steps, and the closer goal should
have a smaller `arrivalStep`.

By default, generated packages use the exact engine and Jolt revisions in the
checked-in recipe template. To target another already published AEGIS commit,
pass its full lowercase SHA. The generator rewrites only the AEGIS manifest
and lock pins and recalculates SwiftPM's `originHash`; it rejects branches,
short SHAs and other input. It validates the lock structure but does not check
that a supplied commit is reachable from the public remote. Confirm the
revision is published before asking SwiftPM to resolve it.

Run this example from the engine root.

```sh
(
set -eu
engine="$PWD"
swift build -c release -j 2 --product aegis-scene
cli="$(swift build -c release --show-bin-path)/aegis-scene"
work="$(mktemp -d)"
cd "$work"
revision="$(git -C "$engine" rev-parse HEAD)"
spec="$(cat "$engine/Examples/CleanRoomGame/Recipe/drive.json")"
python3 "$engine/Scripts/create-clean-room-game.py" PinnedDrive \
  --scene-cli "$cli" --recipe "$spec" --engine-revision "$revision"
python3 "$engine/Scripts/create-clean-room-game.py" PinnedDrive --verify \
  --scene-cli "$cli" --recipe "$spec" --engine-revision "$revision"
swift build --package-path PinnedDrive -c release -j 2 \
  --force-resolved-versions --product CleanRoomGame
PinnedDrive/.build/release/CleanRoomGame
)
```

The example uses the checked-out commit. For a publishable independent
consumer, use a reviewed commit already available from the configured remote;
a local or uncommitted source tree is not included by the generated package.

## Save and resume a regional delivery

Version 2 adds one required integer, `handoffZMeters` from −5 to −1, to the
same goal range and 512-byte limit. It also accepts an optional
[`vehicleSHA256`](#replace-the-regional-vehicle). Both versions reject unknown
or duplicate keys. Version 2 pins AEGIS to `d554379039a222f4429949230b4bb9e9de28da8e`
with the same Jolt revision as version 1. From the engine root run

```sh
(
set -eu
engine="$PWD"
swift build -c release -j 2 --product aegis-scene
cli="$(swift build -c release --show-bin-path)/aegis-scene"
work="$(mktemp -d)"
cd "$work"
spec="$(cat "$engine/Examples/CleanRoomGame/Recipe/Regional/drive.json")"
python3 "$engine/Scripts/create-clean-room-game.py" Courier --scene-cli "$cli" --recipe "$spec"
python3 "$engine/Scripts/create-clean-room-game.py" Courier --scene-cli "$cli" --recipe "$spec" --verify
swift build --package-path Courier -c release -j 2 --force-resolved-versions --product CleanRoomGame
game="$work/Courier/.build/release/CleanRoomGame"
"$game" --inspect
"$game"
"$game" --save Trip
"$game" --inspect-save Trip
"$game" --resume Trip
"$game" --finish Trip
"$game" --inspect-save Trip
)
```

Inspection validates resources at step zero. The default run walks 45 ticks,
enters the car on tick 46 and drives until the first tick **less than 3 m**
from the marker, with a 417-tick limit. For the example, compare the full
and resumed JSON reports. Both should cross at step 131 and finish at step
197 with owner 2 and one delivery. The run ends at about −17.13 m for the
−20 m objective.

Use a new directory name for each save (1–48 ASCII letters, digits,
underscores or hyphens in a trusted working directory). Give the game
exclusive use of that directory and its two slots and staging file.
Run only one command at a time. Use disposable saves for testing.

| Command | Behavior |
| --- | --- |
| `--save Trip` | Create two generations at the crossing, before and after transferring the courier, activity and scheduled event. Both capture the same moving vehicle. |
| `--inspect-save Trip` | Read the selected generation without applying a transfer or finishing the objective. |
| `--resume Trip` | Continue the saved trip in memory. Leave both generations unchanged. |
| `--finish Trip` | Continue and atomically publish the completed objective, relationship, consumed event and final vehicle state. A repeated finish returns the completed report without writing again. |

For a separate interactive driving checkpoint, keep `Trip` unchanged and run
`"$game" --play-save Trip Live` in the same trusted working directory. After
the restored crossing, steer while driving in the destination district. The
window reports the first successful checkpoint and, if driving continues, a
second at least ten ticks later. The first is usable as soon as it succeeds;
the second requires another eligible frame after the first write completes.
Reset, delivery or the 3,600-tick window can end the opportunity with fewer
than two saves. A reset after publication leaves the earlier checkpoint intact.
Use a new slot for another attempt. Restore with
`"$game" --play-restore Trip Live`. Both slots require exclusive access, and
the original scripted `Trip` must remain unchanged and available. If both live
generations were saved, a truncated or checksum-damaged newest generation can
fall back to the older one. A checksum-valid record that fails game validation
is rejected rather than silently replaced by the older record. Normal window close or Quit waits for an
already admitted write to reach an outcome; quitting does not start a save,
and a failed write still permits exit. Wait for the success message to confirm
publication. Forced termination, stalled storage and retirement of the separate
game scheduler are not covered. This bounded example is not a general gameplay
save system.

To test the separate on-foot path, use `"$game" --play-save-foot Trip Foot`,
stop and exit the vehicle in the district, then walk. The versioned record
preserves this fixture's gait phase and blend for its diagnostic rig; it is
not a general animation-graph save format. `--play-restore Trip Foot` restores
the selected checkpoint. The saved character and parked car must be in the
district. A bounded preflight refuses routes where the car reaches the goal
before it can stop, before creating the new slot. Use a different new slot for
`--live-foot-check Trip FootCheck`, which compares restored gait and continued
state headlessly. These checks do not establish visual continuity or physical
presentation.

For disposable headless checks, `--live-save-check Trip Live` writes up to two
generations using a steered simulation; a short route can finish before the
second is eligible. `--live-inspect Trip Live` validates and
inspects it in a fresh process. They exercise the game-owned writer and restore
state, not an interactive window or physical presentation. The live format
binds the saved record to the original handoff bytes and verifies the two
regional pages against that handoff. Checksums detect corruption; they do not
authenticate a save against an adversary.

For new saves, [the simulation record](world-state.md#saving-simulation-state-with-regions)
restores motion at the recorded tick without driving the approach again.
The game checks the content ID, both pages, input state, and the analytic
first crossing for the straight lane. After boarding on tick 46, drive tick
`n` has speed `n/10` m/s and Z `2 − n(n+1)/1200` m before Float rounding.
The supported trips finish within 159 drive ticks, below the speed cap.
Acceptance requires the expected tick, less than 0.002 m and 0.002 m/s
error for the car and less than 0.0001 m error for the boarding position.

The report field `fallback` means the pre-transfer generation was selected
and ownership needs transferring. If the final save is damaged and the
post-transfer crossing survives, inspection reports `saved` and `fallback:
false`. Finish again to restore completion. A failed write leaves the prior
valid generation available. This sample has no external delivery side effects.

Only old page-only saves from the previous regional recipe reconstruct
the crossing by replaying the fixed inputs. Their pages must match the
expected assignment exactly. Finish writes the new format. Keep a copy
before migration because older binaries cannot read the new generation.
Use the original generator checkout to verify previously generated source
trees. This revision intentionally changes the regional source and pin.

Failures exit 1 with JSON on stderr. Check arguments for `usage`, restore
the verified bundle for `resources`, check the save location and generations
for `checkpoint`, and use the original matching recipe for `mismatch`.
A `route` failure indicates a simulation or assignment invariant failed.
Keep failed saves for inspection and retry under a fresh name.

## Play and inspect the regional route

After building the version 2 package, run the executable from a terminal
in a graphical macOS session. Use the first path below for a SwiftPM build
or the second for a locally packaged copy. Choose just one.

```sh
Courier/.build/release/CleanRoomGame --play
Build/CleanRoomGame.app/Contents/MacOS/CleanRoomGame --play
```

The native host opens a window and takes focus. Move forward with W or
Up. Steer with A/D or Left/Right. S or Down reverses. Walk close to the
car, tap E to enter and drive across the amber line to the green delivery
markings. The title displays instructions and completion. Stop before
pressing E to exit. R resets the trip. Escape closes the window.
Interactive steering uses the same layout and street simulation as the
scripted trip. `--play` and `--play-resume` do not write checkpoints. The
scripted checkpoint commands above accept the defined fixed-input route only.

Use `--play-resume SLOT` to open the native route from a previously validated
scripted checkpoint. The slot is read without modification. A recovered
pre-transfer generation transfers ownership in memory before play; a completed
delivery stays complete. The game restores its objective and two regional pages,
initializes courier motion from the saved snapshot, advances a pending event once
on the next accepted tick, and resets
to a fresh route on R. State errors are shown in the title and require reset.
This is not an interactive save or a general arbitrary-route persistence format.

`--play-resume-check SLOT` exercises the same game-owned resume state in a fresh
process without a window. It validates the saved state and remaining scripted
route, checks one extra tick after delivery, and verifies reset. Its
`offscreen-state-only` result does not establish native presentation or visual
quality.

### Supplying actors from a game

The regional template builds an original 2,080-vertex courier with ten
materials in [CourierFigure.swift](../../Examples/CleanRoomGame/Recipe/Regional/CourierFigure.swift)
and a rigid 3,716-vertex coupe with six materials in
[Actors.swift](../../Examples/CleanRoomGame/Recipe/Regional/Actors.swift).
The game opts into two filtered 512 × 512 directional shadow maps
following the camera target. The courier uses a 25-joint diagnostic
skeleton, up to two weights per vertex and a 1 MiB logical skin buffer
allowance. Adjacent sections share normals along the sleeves and trousers.
[CourierArms.swift](../../Examples/CleanRoomGame/Recipe/Regional/CourierArms.swift)
samples an original 162-key clip for the chest, head, shoulders, elbows,
wrists and ten digit bases. Each finger bends as a single segment.
The legs use two-bone fitting. The contact check tracks corresponding
outsole vertices across each stance so equal-height points cannot swap
anchors. No individual finger joints beyond the base, grasping, anatomical
calibration or facial animation are included.

On engine revisions providing `SceneMeshResourceTable.bindingStreetActors`,
register the vehicle and pedestrian in one table. Bind both handles on that
table and pass the returned value to `StreetRenderer(meshTable:)` for direct
inspection and `NativeStreetPresentation(actorMeshes:update:reset:)` for play.
Check the optional result before launching. An absent table keeps the original
lab boxes. An unbound table passed as native actors fails startup.

Author in metres with a ground-centred pivot, +Y up and −Z forward. The
simulation supplies position and heading and hides the pedestrian when
driving. Decoration stays at the world origin. Both colour and directional
shadow passes use the same placements. Use the bounded street layout (local
coordinates within ±1024 m, footprint dimensions 1–256 m, at most 64 buildings
and eight interiors). These limits apply to this sample renderer only.
Keep the registration fixed. Explicit scene streaming and the box-specific
motion diagnostic are separate paths. Geometry replacement
does not change collision, steering, camera or checkpoint state.

Engine revisions with the pedestrian pose overload also support one
game-owned skin. Bind a dedicated pedestrian handle and matching mesh in
`StreetMeshSkin`. Use `NativeStreetPresentation.skinFrameCount` slots and
budget for the immutable inputs plus one palette and output per slot.
Supply the skin and a pose callback to `NativeStreetPresentation`. Use
`onStep` to advance game animation from each accepted simulation snapshot,
including catch-up steps. Direct users can observe the same steps with
`StreetSimulation.advance(elapsed:controls:onStep:)`. The host
samples after the feedback update on foot, skips sampling while driving
and calls the game's reset callback on restart. Invalid poses reject the
frame. No previous pose or rigid substitute is drawn.

For direct drawing pass the same table and skin to the renderer. On foot
call `encodeSkinned(scene:pose:slot:aspect:pass:command:elapsed:)` on its
queue. Submit even a deformation-only result to retire work, present only
a scene result, and reuse the slot after completion. While driving use
the ordinary scene encoder. The same deformed vertices feed directional
shadows and colour. This path does not produce skinned motion history.

### Replace the regional vehicle

To replace the coupe without editing Swift, cook one original or licensed
rigid vehicle with the [static mesh compiler](static-mesh.md). Keep its
source and rights record in the game. Use metres, +Y up, −Z forward and a
ground-centred pivot. The route keeps its original collision proxy,
controls and checkpoints. The mesh changes appearance only.

From the engine root, set `VEHICLE_GLTF` to the absolute path of the input
in the supported glTF subset. The following example requires Metal for the
four offscreen previews.

```sh
(
set -eu
engine="$PWD"
swift build -c release -j 2 --product aegis-scene
swift build -c release -j 2 --product aegis-benchmark
bin="$(swift build -c release --show-bin-path)"
cd "$(mktemp -d)"
"$bin/aegis-benchmark" --compile-static-gltf "$VEHICLE_GLTF" vehicle.mesh
digest="$(shasum -a 256 vehicle.mesh | cut -d ' ' -f 1)"
spec="$(printf '{"schemaVersion":2,"goalZMeters":-20,"handoffZMeters":-4,"vehicleSHA256":"%s"}' "$digest")"
generate_van_project() {
    python3 -B "$engine/Scripts/create-clean-room-game.py" Van --recipe "$spec" \
        --scene-cli "$bin/aegis-scene" --engine-revision e7cfbecc15c0f1d88ca3f868956a3fe30dfd57e8 "$@"
}
generate_van_project
generate_van_project --verify
generate_van_project --package Review --with-previews
game="$PWD/Review/CleanRoomGame.app/Contents/MacOS/CleanRoomGame"
"$game" --inspect-vehicle
"$game" --save Trip
"$game" --resume Trip
echo "$PWD/Review"
)
```

Keep the same regular, single-link `vehicle.mesh` in the working directory
for generation, verification and packaging. The brief accepts only its
64-character lowercase SHA-256. The generator checks 1–786,432 bytes,
the digest and the decoded mesh through `aegis-scene validate` using
`Van/vehicle-scene.json` and mesh ID 10. The separate goal keeps ID 9.
The vehicle may use up to 2 MiB of logical mesh data. The pack format's
own vertex, material and index limits also apply.

`--verify` checks reproducibility. The generated executable checks fit on
every launch, including before it creates a save. Each vertex must be within
2.35 m of the Y axis and between −0.05 and 2.5 m high. `--inspect-vehicle`
checks registration with the courier under an 8 MiB logical table budget.
Packaging requires this check and records the digest, counts and logical
sizes in `receipt.json` under `vehicle`. These counts exclude GPU allocations.
If launch reports `resources`, check the mesh dimensions and digest, then
recook and regenerate in a new directory. A missing or changed required
resource fails closed. Omitting the field from a fresh brief keeps the coupe.

### Inspect the four stages and two stride samples

To inspect the same four stages without opening a window, use a fresh
output directory and the executable from the regional package.

```sh
(
set -eu
game="$PWD/Build/CleanRoomGame.app/Contents/MacOS/CleanRoomGame"
out="$(mktemp -d)"
"$game" --play-render-check
for stage in approach stride-left stride-right driving handoff delivered; do
  "$game" --capture-stage "$stage" > "$out/$stage.png"
done
"$game" --capture-cycle > "$out/stride.bgra"
shasum -a 256 "$out/stride.bgra"
echo "$out"
)
```

The control runs the scripted delivery, takes snapshots at start, boarding,
transfer and delivery, and draws them with the same public street renderer,
actors, shadows and decoration used by the window. The window title carries
the objective, so check the JSON for completion in offscreen runs.
The JSON reports the route and
SHA-256 digests of 640 × 360 BGRA pixels. The four hashes must differ and
a reset must reproduce the start. Capture writes one sRGB PNG to stdout
only after these checks pass. Invalid names return `usage`. A `render`
failure requires checking Metal access and the packaged shader bundle.
`nativeStartup` indicates window startup failed.

[`CourierMotion.swift`](../../Examples/CleanRoomGame/Recipe/Regional/CourierMotion.swift)
advances a 1.32 m stride from signed distance travelled on accepted steps.
The feet use two-bone fitting on a flat plane. The game blends from and
to rest over eight moving or stationary ticks. It clears phase on boarding
and seeds a new position on exit. Live play samples the resulting pose
once per on-foot render update.

`strideCheck` covers the same straight 45-tick approach. From tick 13,
each 12-tick stance must stay within 2 mm of its initial world contact
and the road surface at y = 0.035 m. The CPU applies the skin palette
to each shoe and measures its lowest vertex. Mid-swing clearance above
the road must reach 60 mm. Raised paint and sidewalks are outside this test.
The two extra PNGs show ticks 18 and 30. To isolate deformation from camera
travel the check also renders both poses at tick 30's position and camera.
At least 100 pixels must differ by eight or more code values on a colour
channel. This counts shadow changes too. Reversing the recorded positions,
stopping, switching to driving and resetting exercise pose recovery. These
checks do not cover foot rotation during turns, slopes, stairs or skin quality.

### Inspect the complete arm swing

The two mid-swing stills miss the peaks of arm movement. `--capture-cycle`
writes the 24 consecutive poses at ticks 13–36 with the placement and
camera held at tick 24. The default and explicit `rear` use the shadowed
street view. Use `--capture-cycle front`, `--capture-cycle side` or
`--capture-cycle hand` to inspect the same poses on the road at the origin,
rotated toward the light without the car, decoration or cast shadows.
These isolate the silhouette and finger motion. They cannot assess
shadow quality. Each output contains
24 headerless, tightly packed 640 × 360 BGRA8 sRGB frames in order
(22,118,400 bytes). Play at 60 frames/s for simulation speed or 15 for
quarter speed. For example, from the printed output directory, use
`ffplay -f rawvideo -pixel_format bgra -video_size 640x360 -framerate 15 -loop 0 stride.bgra`.
The generator and game do not require FFmpeg.

Compare the SHA-256 of the rear stream with `strideCheck.arms.cycleSHA256`
from the same local build and device. All 24 frames must differ. The
check requires each wrist to travel at least 0.35 m along the forward axis,
with opposite swings exceeding 0.30 m between ticks 24 and 36. Each elbow
must bend through at least 0.25 radians. A wrist may move at most 0.15 m
between adjacent samples, including the wrap. Forearm and hand vertices
must clear a conservative 0.24 m jacket envelope on each side by 1 mm in chest coordinates
during this cycle. Each fingertip must travel at least 2 mm along its
wrist-local x axis across the cycle (`minimumDigitTravelMeters`).
This proxy excludes the shoulders and other body parts.

At each peak the check resets one shoulder, elbow and wrist to their localrest poses while holding the digit angles unchanged.
The two unshadowed renders must differ by at least 40 pixels using the
same eight-code threshold. This extra renderer and the raw capture buffer
are for offscreen inspection only. These are fixture regression limits,
not physiological standards or a general garment penetration test.

These are diagnostic street meshes and fixed offscreen frames. The test
cannot establish live input, physical presentation, photorealism, smooth
camera motion or sustained performance. Keep captures separate from the
source project and any real saves.

## Verify before the first build

Run `--verify` with the original recipe, trusted checkout and scene CLI.
Keep the generator revision alongside the engine pin. For projects from
older templates, use their original generator or regenerate in a fresh
directory before comparing them.
The generator stages a fresh copy in the trusted parent directory and
compares every file, including the manifest, lock and receipt. It does
not run SwiftPM or execute files from the project. Success returns
`status: verified` and the reproduced provenance. The verification is for
an exclusively owned, pristine directory at the time of comparison.
It cannot protect against a concurrent writer or later modification.

The subshell stops on failure before running a rejected manifest.
Missing, changed, symlinked, hard-linked or unexpected entries fail verification. This
includes build output and intentional edits. Preserve the existing project
and regenerate under another name to compare changes. For
`template.unreviewed_lock`, restore a trusted checkout of the generator and
both templates. Never repair a failed comparison by running the submitted
manifest. Keep the source checkout and original brief under your control.

## Package a generated game locally

Use `--package OUTPUT` on a pristine project **before** building it in place.
If you have already built or edited it, keep that directory and regenerate
from the same recipe in a fresh directory. The command never executes a
submitted manifest. It compares the whole tree to trusted regeneration
and compiles only the regenerated copy.

If you supplied `--engine-revision`, repeat the same option and SHA for
`--verify` and `--package`. Regional packaging checks the engine revision
against [the reviewed shader inventories](../../Scripts/clean_room_package.py)
before building. It supports the default regional pin and
`e7cfbecc15c0f1d88ca3f868956a3fe30dfd57e8`. For
`package.unreviewed_regional_revision`, regenerate with a supported pin or
review the new revision's shader changes before adding its inventory.
The packager checks the actual checkout and shader bytes after the build.

From the engine root, the following example creates the regional app and
runs its command-line entry point. Use the version 1 recipe instead for
the original uninterrupted drive.

```sh
(
set -eu
engine="$PWD"
swift build -c release -j 2 --product aegis-scene
cli="$(swift build -c release --show-bin-path)/aegis-scene"
work="$(mktemp -d)"
cd "$work"
spec="$(cat "$engine/Examples/CleanRoomGame/Recipe/Regional/drive.json")"
python3 "$engine/Scripts/create-clean-room-game.py" Courier --recipe "$spec" --scene-cli "$cli"
python3 "$engine/Scripts/create-clean-room-game.py" Courier --recipe "$spec" --scene-cli "$cli" --package Build
/usr/bin/codesign --verify --strict Build/CleanRoomGame.app
Build/CleanRoomGame.app/Contents/MacOS/CleanRoomGame
echo "$work/Build"
)
```

Both names follow the same ASCII leaf rules. Choose a trusted writable
parent. The two-job release build has a 300-second deadline. The tool checks
both Git checkout pins and the manifest and lock hashes, verifies the copied
resources, then ad-hoc signs the app. It moves the app and removes the build
tree before checking the signature, macOS 14 deployment metadata and
headless gameplay. Each headless gameplay check gets five seconds. The regional checks also
inspect, save, resume, finish and reload in a disposable directory.

Only a successful run publishes the new directory. It contains the app and
`receipt.json`. The receipt records the recipe, input hashes, revisions,
host, architectures, Swift toolchain, signed file hashes, timings and result.
The package duration includes building and testing. Child RSS is the
largest child high-water mark on macOS, not aggregate memory. Keep a
trusted copy for comparison. Local hashes and the ad-hoc signature do not
establish publisher identity. Separate builds may have different signatures
and metadata. The default launch stays headless. Use `--play` explicitly
for the regional window. There is no distribution signature or notarization.
A newer host cannot establish launch compatibility on macOS 14.

For `package.phase_failed`, inspect the failed phase on stderr, check the
local Swift toolchain, dependency access and signing tools, and retry with
a free output name. A failed check must never be bypassed by launching an
unverified submitted project.

### Inspect the packaged regional route

For a version 2 project on a Metal host, add `--with-previews` to
the package invocation above. For example, inside that same shell,
use a fresh output name and keep the generated Courier tree pristine.

```sh
python3 -B "$engine/Scripts/create-clean-room-game.py" Courier \
  --recipe "$spec" --scene-cli "$cli" --package Review --with-previews &&
swift "$engine/Scripts/compare-route-png.swift" --inspect-bgra 640 360 Review/previews \
  approach.png driving.png handoff.png delivered.png
```

This runs the relocated, ad-hoc signed executable after removing its
build tree. It renders the scripted trip twice in fresh processes, with
four separate stage captures in between. The tool compares the route
with headless completion and checks the stride, reset and stage hashes.
It decodes each opaque PNG to sRGB BGRA and compares its exact pixel
hash with the corresponding stage. Each render invocation has a
30-second deadline. The shared PNG reader has 60 seconds. The tool checks
returned render reports against 4,096 characters and completed PNGs
against 2,000,000 bytes each. These checks apply to the trusted template.

The optional `previews` object in `receipt.json` contains the render
report, `restartMatched` and `pngSHA256` keyed by filename. Use
`previews.render.pixelsSHA256` for decoded pixels and `result.deliveries`
for the actual objective. A picture alone does not indicate completion.
The four images live in the output's `previews/` directory outside the
signed app. Retain the receipt separately when comparing copies.

A rejected check leaves the requested output absent. For
`package.preview_pixels_mismatch`, inspect the selected camera and
color encoding. For `package.render_restart_mismatch`, compare two
fresh `--play-render-check` reports. Use the default package command
when only headless validation is required. It omits previews entirely.
The version 1 recipe and verification-only mode reject `--with-previews`.
This offscreen check opens no window and makes no display claim.

## Rejection and recovery

Use a new ASCII project name beginning with a letter, followed by at most
47 letters, digits, underscores or hyphens. Existing entries, including links,
are refused. A generation error exits with status 1 and a JSON `code`.
For example, try −8, expect `recipe.goalZMeters_must_be_integer_minus22_to_minus9`,
then retry with −12 under the same unused name. The generator stages under the
trusted parent and requires a filesystem supporting Darwin exclusive rename.
It trusts the checkout, template directories and selected scene executable.
The scene edit is limited to 4,096 output bytes while it runs. Packaging
limits gameplay and render reports to 4,096 bytes and each preview PNG to
2,000,000 bytes; other captured phase output is limited to 65,536 bytes.
Overflow stops the phase's process group and leaves the requested generator
destination unpublished. The selected tools remain trusted: a child that
deliberately detaches into a different process group is outside this cleanup
contract. Inherited build logs are not captured by these limits.
Never take these from the brief. The version 1 runtime reads one local scene and one
mesh of at most 4 KiB each and exits with `CLEAN_ROOM_GAME_ERROR` on rejection.
Rerun a known-good package or reproduce it from the original recipe.

`provenance.json` records SHA-256 for the generated inputs and the exact
SwiftPM revisions. The version 1 template locks AEGIS to
`e9120d3af772dd4d349eb8b335482600d44eff26` and JoltPhysics to
`31563d34c249147beadee0eb61994dc3b65b57bf`. Keep the manifest and lock
together. The original clean-room package still tests `8d216048`.
The game, marker triangle and fixtures are engine-authored. Hashes support
local source comparison and do not establish independent authorship.

## Regression check

From the engine root run
`python3 Scripts/test-clean-room-recipe.py .build/release/aegis-scene`.
The test compares two fresh generations byte for byte, checks destination
and input rejection, verifies the actual resolved checkouts, then launches
the release executable from outside its package. It damages the disposable
bundle, requires clean failures and restores it. The test then substitutes
a generated scene for each supported integer goal and launches a fresh
process each time. The arrival tick must increase strictly with distance.
Restoring the original scene must reproduce the original result.
Each authoring invocation and launch has a five-second timeout. The two-job release build has a 300-second timeout.

Two local Swift 6.4 runs on macOS 27.0.1 reached the −20 m and −12 m objectives
on steps 208 and 172. Generation took 0.071 and 0.422 s. The builds with
cached dependencies took 34.26 and 31.79 s. Maximum child RSS reported by
the test process was 806,928,384 and 847,839,232 bytes respectively.
A follow-up sweep reached all 14 goals. The closest marker at −9 m took
155 steps, the farthest at −22 m took 216, and an independently launched
−18 m package took 200. Each simulation finished all 417 steps.

The regional regression uses a separate pinned release build. It compares
all 70 boundary and destination combinations against uninterrupted play.
It verifies source and lock tamper detection, legacy fixture hashes, refusal
of inconsistent checksummed saves, staging failure, recovery from damaged
generations, and byte preservation on repeated finish.

Run `python3 -B Scripts/test-clean-room-packaging.py .build/release/aegis-scene`
for both package versions. It tests input rejection before building,
a second move into a path with spaces, signature and file inventory,
invalid gameplay reports and deliberate scene damage. On a Metal device
append `--require-metal` to exercise the regional preview package,
reject swapped stages and independently verify stride-cycle readback and
PNG output after the second move. Default packaging verifies the pinned
shader set without requiring GPU access.
To repeat the regional checks alone with the newer reviewed shader set,
append `--regional-revision e7cfbecc15c0f1d88ca3f868956a3fe30dfd57e8`.
Use `--vehicle-fixture` for a separate regional run that registers a
diagnostic triangle, rejects a substituted pack before saving and verifies
recovery after restoration.

Native presentation, general game generation, packaged distribution, independent
agent qualification and production hardware tiers remain open.

## Independent source-only handoff audit

Before transferring a freshly created fixture to another worker, retain the
SHA-256 of its exact `provenance.json` bytes outside the editable candidate.
An independently anchored pristine-tree audit is available without Swift,
a scene CLI or a build:

```sh
python3 "$engine/Scripts/create-clean-room-game.py" Courier \
  --audit-provenance "$REVIEWED_PROVENANCE_SHA256"
```

The audit is read-only, accepts only a simple child directory name, checks
the exact receipt byte anchor, closed recipe-specific file set, reviewed
SwiftPM lock and pin, and every pristine file digest. It opens nested
directories by descriptor without following symlinks; links, missing or extra
entries and changed bytes fail before any build or project execution. The
output labels itself `pristine_source_bytes_only`. The caller must retain the
trusted anchor independently; a self-reported candidate digest alone is not
provenance. It checks source identity/consistency, not game correctness or
rights, and does not replace the regeneration, build, packaging or independent
consumer gates in #90/#15. No test/build executed for this source draft.
