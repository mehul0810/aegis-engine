# Generate and change a headless driving game

A developer or coding agent can create a separate SwiftPM package, drive to
a marker, move the destination and replay the result. The engine-owned route
uses only `AegisCore` and `AegisAssets`. It needs macOS 14 or later, Python 3.9+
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

The supported brief is “enter the vehicle, drive down the lane and reach a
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

## Verify before the first build

Run `--verify` with the original recipe, trusted checkout and scene CLI.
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

## Rejection and recovery

Use a new ASCII project name beginning with a letter, followed by at most
47 letters, digits, underscores or hyphens. Existing entries, including links,
are refused. A generation error exits with status 1 and a JSON `code`.
For example, try −8, expect `recipe.goalZMeters_must_be_integer_minus22_to_minus9`,
then retry with −12 under the same unused name. The generator stages under the
trusted parent and requires a filesystem supporting Darwin exclusive rename.
It trusts the checkout, template directories and selected scene executable.
Never take these from the brief. The runtime reads one local scene and one
mesh of at most 4 KiB each and exits with `CLEAN_ROOM_GAME_ERROR` on rejection.
Rerun a known-good package or reproduce it from the original recipe.

`provenance.json` records SHA-256 for the generated inputs and the exact
SwiftPM revisions. The template locks AEGIS to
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

Native
presentation, general game generation, packaged distribution, independent
agent qualification and production hardware tiers remain open.
