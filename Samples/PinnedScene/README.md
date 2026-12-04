# Standalone pinned AEGIS scene

Copy this directory to a separate checkout or working directory. It is a complete SwiftPM sample
with one exact GitHub dependency and no local path overrides. The two original synthetic panels
are bundled V5 material fixtures. The versioned JSON file describes the camera and mesh placement.

```sh
swift package resolve
swift test
swift build -c release
swift run -c release PinnedScene --inspect
swift run -c release PinnedScene --play-check
swift run -c release PinnedScene --overlay-layout-check
swift run -c release PinnedScene --play-render-check
python3 Scripts/check.py "$(swift build -c release --show-bin-path)/PinnedScene"
swift run -c release PinnedScene --window-smoke
```

`--inspect` validates bundled scene and asset data and prints JSON without requesting a Metal device
or window. `--window-smoke` asks for three presentation callbacks from a background window and
requires a native macOS graphics session. Run without arguments for the panel challenge and its
game-owned objective overlay. The overlay reports **In progress**, **Ready to interact**, and
**Complete** in text, and gives a nearby interaction prompt and reset instruction. The beacon also
changes color, but the objective and accessibility labels come from game state.

The current sample bindings are A or ← to move left, D or → to move right, E to interact when
nearby, and R to reset. These are the actual `NativeStreetApp` key bindings used by the sample's
horizontal objective input. The overlay stays anchored to the upper-left while the window resizes,
does not take keyboard focus, and exposes a native accessibility group with a complete status and
control label. This is an example owned by the pinned game, not a reusable UI engine.

`swift test` checks the game-owned objective reducer through its start, proximity, interaction,
completion and reset transitions. `--play-check` drives the same game update with a fixed input
sequence without creating a window or requesting a GPU. It reports the overlay status and controls
at each transition.
`--overlay-layout-check` creates only in-memory AppKit views and checks the panel's placement at
three content widths, text contrast and accessibility metadata without making a window visible.
`--play-render-check` adds 256 × 256 offscreen Metal readbacks. It requires a visible pixel change
when the objective completes and byte-identical pixels after reset. It also
reports pixel changes at the start and objective approach against same-pose
controls with the first mesh placement removed.

Edit `Sources/PinnedScene/Fixtures/scene.json` to change the camera or the placement of the two
bundled assets, then rebuild. The source accepts only its two named asset slots. Use the engine's
validation and mesh resource APIs directly when building a game with its own data contract.

### Manual recook preview

The sample has an opt-in manual preview path for local asset edits. It has no file watcher. Copy
`scene.json`, `left.mesh.json`, and `right.mesh.json` into a staging directory, cook or edit one mesh
pack there, then start the sample with that directory:

```sh
swift run -c release PinnedScene --manual-preview-dir /absolute/path/to/staged-assets
```

Press **F5** to validate and preview the staged table. The scene must keep its resource IDs, camera,
and placements; one registered mesh may change per swap. The left mesh is placed twice, so one
recooked pack updates both copies while the right mesh and panel challenge state remain in place.
The host waits for the current mesh command to retire, stages the complete bounded table, checks the
logical old-table plus candidate-mesh overlap budget, and adopts at the next frame boundary. A
failed preflight, budget check, or upload keeps the last good scene and prints the rejection reason.
The host reports stage/upload time and logical mesh bytes when it adopts a candidate. When built
against the receipt-enabled engine revision, a bounded receipt reports F5 request-to-stage,
stage/upload duration, request-to-scene-command commit,
and request-to-first Metal drawable presentation, plus the time from that command commit to
presentation. It prints a timed presentation receipt only after a finite positive drawable
`presentedTime`. A no-draw frame creates no attempt. A zero timestamp means the drawable was not
presented or its frame was dropped, so the request remains eligible for a later drawable. Every
scene drawable is observed while the fixed callback budget permits and that revision has no positive
timestamp candidate; positive timestamps are compared by their actual presentation time, not
callback delivery order. Before a receipt is reported, all still-pending tracked drawables committed
at or before the candidate presentation time must resolve. An invalid or inconsistent earlier timestamp, or exhaustion of the bounded
observation budget before that drawable resolves, suppresses first-presentation timing. A missing
callback remains pending within the fixed limit; the sample does not guess. Receipts are keyed by
request and mesh handle so a delayed callback cannot be credited to a later request. The callback
and revision state are capped; if a receipt cannot be tracked, the sample says so rather than
guessing. Presentation timing starts at the F5 key event, so it excludes cooking done before the
keypress and does not prove what a person could see on the display. The logical byte count is not
physical GPU or process residency.

#### Manual visible acceptance procedure

This procedure is prepared for the pinned sample's fixed fixtures and controls and has not been run
in a foreground window. It checks both left-mesh placements, the unrelated right-mesh placement,
game state, last-good retention, and recovery after a later valid recook. It has not been run in a
foreground window. The current sample pin is `73fcbdeb0341b463a362feda14920c793dd1fc5e`, which
predates the presentation receipt in this draft. That pin can validate the visible swap and recovery,
but it has no request ID or `presentedTime` receipt. The timing steps below require a durable
main-branch engine revision containing `ManualMeshPreviewReceiptTracker`. Before recording those
results, update both the package manifest and lockfile to that durable revision, then build and
preflight the exact pin. Do not treat the current pin's old first-frame-commit message or a PR-head
ref as receipt evidence. The foreground procedure remains for the coordinated native Mac run.

From `Samples/PinnedScene`, stage a copy of the three fixed inputs and save a recovery copy outside
that directory:

```sh
stage="$(mktemp -d "${TMPDIR:-/tmp}/aegis-preview-stage.XXXXXX")"
backup="$(mktemp -d "${TMPDIR:-/tmp}/aegis-preview-backup.XXXXXX")"
cp Sources/PinnedScene/Fixtures/scene.json "$stage/scene.json"
cp Sources/PinnedScene/Fixtures/left.mesh.json "$stage/left.mesh.json"
cp Sources/PinnedScene/Fixtures/right.mesh.json "$stage/right.mesh.json"
cp "$stage/left.mesh.json" "$backup/left.mesh.json"
```

Change both left-panel material colors to magenta while keeping its geometry and scene unchanged,
then run the bounded preflight before opening the sample:

```sh
python3 - "$stage/left.mesh.json" 0.9 0.05 1.0 <<'PY'
import json
import sys

path, *rgb = sys.argv[1:]
pack = json.load(open(path, encoding="utf-8"))
color = [float(channel) for channel in rgb]
for material in pack["materials"]:
    material["linearColor"] = color
with open(path, "w", encoding="utf-8") as output:
    json.dump(pack, output, separators=(",", ":"))
    output.write("\n")
PY
swift build -c release --force-resolved-versions
swift run -c release PinnedScene --manual-preview-preflight "$stage"
```

Launch the pinned sample with the staged directory:

```sh
swift run -c release PinnedScene --manual-preview-dir "$stage"
```

In the window, move to the beacon with **A** or **D**, press **E** to complete the objective, and
confirm that the overlay says **Complete**. Record the initial left-panel colors, right-panel
colors, and objective state. Press **F5** once. Confirm both left placements turn magenta, the
single right placement keeps its original color, and the objective still says **Complete**. With the
receipt-enabled pin, record the matching request ID's request-to-stage time, stage/upload duration,
and logical mesh bytes current/maximum from the adoption line. The current `73fcbde` pin reports the
stage/upload duration and logical byte count by handle, but has no request ID. That logical limit is
the preview's enforced overlap budget; it is not physical GPU or process residency. If Metal supplies
a usable timestamp on the receipt-enabled pin, record request-to-scene-command-commit,
request-to-first-presentation,
and commit-to-presentation. If Metal sends zero `presentedTime`, record the dropped-drawable message;
that request remains eligible for a later drawable. If Metal sends an invalid timestamp or the
bounded tracking window reports a gap, record that timing was unavailable. The sample will not
mislabel a later presentation as the first. Use a
separate stopwatch from the start of the recook/edit to the first visibly changed left panel to
record cook-to-visible time; note the F5 press separately. Keep that human observation separate
from the Metal presentation receipt. Do not use headless render checks as evidence of this visible
result.

To test last-good recovery, replace the staged left pack with malformed JSON and press **F5** again:

```sh
printf '%s\n' '{"version":5,"vertices":[' > "$stage/left.mesh.json"
```

Confirm the sample reports rejection and the two left panels remain magenta, the right panel remains
unchanged, and the objective remains **Complete**. Then edit the saved valid left pack to cyan and
restore it to the staging directory:

```sh
python3 - "$backup/left.mesh.json" 0.0 0.8 1.0 <<'PY'
import json
import sys

path, *rgb = sys.argv[1:]
pack = json.load(open(path, encoding="utf-8"))
color = [float(channel) for channel in rgb]
for material in pack["materials"]:
    material["linearColor"] = color
with open(path, "w", encoding="utf-8") as output:
    json.dump(pack, output, separators=(",", ":"))
    output.write("\n")
PY
cp "$backup/left.mesh.json" "$stage/left.mesh.json"
swift run -c release PinnedScene --manual-preview-preflight "$stage"
```

Press **F5** a third time. Confirm both left panels turn cyan, the single right panel is still unchanged,
and the objective remains **Complete**. Record the new request ID and receipt separately from the
first one, and repeat the separate cook-to-visible stopwatch. The first positive `presentedTime` confirms that Metal presented the correlated drawable;
it is an F5-to-presentation receipt, not cook-to-visible measurement or a person-at-the-display
observation. Those visual observations remain a separate manual acceptance result.

To validate the staged files without opening a window or requesting a Metal device, run:

```sh
swift run -c release PinnedScene --manual-preview-preflight /absolute/path/to/staged-assets
```

The command reports changed and unchanged mesh IDs, placement count, and the logical overlap cap.
The regression script exercises a valid single-mesh recook, scene and multi-mesh rejection, malformed
packs, and symlink rejection:

```sh
python3 Scripts/test-manual-preview-preflight.py "$(swift build -c release --show-bin-path)/PinnedScene"
```

See the [headless checkpoint smoke](CHECKPOINT.md) to save an approach and resume it in a fresh process.

## Local macOS app

```sh
python3 Scripts/package-app.py /tmp/pinned-scene-app
python3 Scripts/check.py /tmp/pinned-scene-app/PinnedScene.app/Contents/MacOS/PinnedScene
/tmp/pinned-scene-app/PinnedScene.app/Contents/MacOS/PinnedScene --play-render-check
/tmp/pinned-scene-app/PinnedScene.app/Contents/MacOS/PinnedScene --window-smoke
```

The first command requires a new output directory with an existing parent. It builds using
`Package.resolved`, copies the executable and three SwiftPM resource bundles, and verifies
a local ad hoc signature before writing the app. See [Apple's bundle layout](https://developer.apple.com/documentation/bundleresources/placing-content-in-a-bundle).

The packaged sample reads its scene bundle from the app's Resources directory. Running the
standalone SwiftPM executable uses its generated resource accessor. On an earlier build with
Apple Swift 6.4 on macOS 27.0.1, a relocated bundle passed the objective readback with the
original build directory out of the way. In the same session, both packaged and standalone
background probes completed GPU work but received only zero presentation timestamps. Packaged
visible presentation, older build toolchains, and older macOS versions still need verification. Developer ID signing, notarization, distribution, and production art remain open.

### Headless relocation check

From this sample directory, choose a new output directory with an existing parent:

```sh
python3 Scripts/check-relocated-app.py "/tmp/pinned scene relocation"
```

The fixture builds a disposable copy of the locked consumer with two Swift jobs, moves the signed
app into the output directory, and deletes the temporary source and build products. It verifies
the relocated signature and runs the existing `--inspect`, `--play-check`, and invalid-argument
checks from an empty working directory with a clean environment. It leaves the app available for
testing the same binary on another Mac.

The packager and relocation checker reject an existing output directory. Each Swift build phase
has a 900-second deadline, each signing or signature-verification phase has a 120-second deadline,
and each relocated signature or headless smoke phase has a 60-second deadline. Override these with
`--build-timeout`, `--sign-timeout`, and, for the relocation checker, `--relocation-timeout` (all
values are seconds). On timeout, the scripts stop the phase's child process group and report its
name, command, working directory, and deadline. If the relocation check is interrupted while the
consumer is packaging, it forwards Ctrl+C to the packager and waits for phase cleanup before
removing temporary staging. A failure before the app is moved removes only the new empty output
directory; a smoke failure after the move keeps the relocated app at the reported path for
inspection.

| macOS | Packaged headless evidence |
| --- | --- |
| 14 | Declared in the package and app plist. The tested arm64 executable records a 14.0 minimum. Runtime untested. |
| 15 (arm64) | Hosted relocation recipe below. Packaged runtime unverified. |
| 27.0.1 (arm64) | Local release build with Xcode 27.0 and Apple Swift 6.4. Relocated signature, scene inspection, deterministic objective/reset, and argument handling passed. |

For a manual keyboard-only native-window pass, exercise the displayed left/right, interact and
reset keys; compare the status text with the beacon; and resize the window to confirm wrapping and
contrast. The headless layout check does not replace that pass.

To check the floor, place that same app on a macOS 14 arm64 host, record `sw_vers` and the
executable SHA-256, verify it with `codesign --verify --strict`, then run `Scripts/check.py`
against its packaged executable from an unrelated directory. Window presentation and Metal
readbacks have their own checks.

### Proposed hosted verification

After checkout in the existing `macos-15` job, the following step exercises the Apple Silicon
runner and leaves the relocated app in runner-local storage. The step selects the image's
Xcode 26.3 for its process. GitHub retired the hosted macOS 14 image on November 2, 2026.
[Runner labels](https://github.com/actions/runner-images#available-images) ·
[macOS 15 arm64 toolchains](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md#xcode) ·
[Retirement notice](https://blog.github.com/changelog/2026-10-01-github-actions-macos-14-runner-image-retirement/)

```yaml
      - name: Verify the relocated arm64 PinnedScene app
        run: |
          set -eu
          sw_vers
          test "$(sw_vers -productVersion | cut -d. -f1)" = 15
          test "$(uname -m)" = arm64
          export DEVELOPER_DIR=/Applications/Xcode_26.3.app/Contents/Developer
          xcodebuild -version
          xcrun swift --version
          xcrun --sdk macosx --show-sdk-version
          out="$(mktemp -d "$RUNNER_TEMP/pinned-scene.XXXXXXXX")/relocated app"
          python3 Samples/PinnedScene/Scripts/check-relocated-app.py "$out"
          app="$out/PinnedScene.app"
          bin="$app/Contents/MacOS/PinnedScene"
          test "$(lipo -archs "$bin")" = arm64
          xcrun vtool -show-build "$bin" > "$out/build-version.txt"
          cat "$out/build-version.txt"
          test "$(awk '$1 == "platform" {print $2}' "$out/build-version.txt")" = MACOS
          test "$(awk '$1 == "minos" {print $2}' "$out/build-version.txt")" = 14.0
          test "$(plutil -extract LSMinimumSystemVersion raw -o - "$app/Contents/Info.plist")" = 14.0
          codesign --verify --strict --verbose=2 "$app"
          codesign -dv --verbose=3 "$app" 2> "$out/signature.txt"
          grep -Fx 'Signature=adhoc' "$out/signature.txt"
          shasum -a 256 "$bin"
```
