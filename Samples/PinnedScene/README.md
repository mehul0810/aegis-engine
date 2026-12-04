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
The host reports stage/upload time, F5-to-first-frame-commit time, and logical mesh bytes. Those
timings stop at command submission, and the byte count is not physical GPU or process residency;
the sample does not report cook-to-visible latency.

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
