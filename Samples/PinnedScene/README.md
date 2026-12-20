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

Before signing, the packager checks the staged resource bytes against the three
current source fixtures and the four engine inputs in the [locked inventory](Scripts/package_inputs.py).
When changing the engine pin, review the exact Package.resolved bytes and update
their SHA-256 alongside the hashes of the declared scene and shader sources at
that revision. Never refresh expected hashes from build output. The manifest,
lock and each staged helper are individually capped at 1 MiB.
Flat and macOS-style bundles may include toolchain-generated Info.plist files.
Missing, extra or changed payload files stop packaging without creating the
destination. Rebuild from clean products if a stale resource is reported.
These checks assume a trusted checkout and toolchain. They do not sandbox SwiftPM
or certify a third-party executable.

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
the relocated signature, rechecks resources and runs the existing `--inspect`, `--play-check`, and invalid-argument
checks from an empty working directory with a clean environment. It leaves the app available for
testing the same binary on another Mac.

After the signature, deployment target and headless checks pass, the checker writes
`relocation.json` beside the app. It records the locked engine revision, lock and
executable digests, resource digests by relative path, architectures, Swift toolchain,
host OS and deployment floor. Resources must be regular files in real directories
with at most 4,096 entries, 16 path components and 512 MiB in total. These limits
also apply separately to staging Sources and Tests together. The executable has
its own 512 MiB bound. Run on each required OS separately.
The receipt covers headless execution on its recorded host only.

On a Mac with Metal, pass `--require-metal` to the relocation checker to
also run `--play-render-check` from the relocated bundle. The optional
`offscreenMetal` receipt records snapshot and pixel change on completion,
exact restoration on reset and the pixel counts changed by removing the
first mesh before and after approaching the marker. Both counts must be
positive within the 256×256 target. Failure leaves no success receipt.
This is an offscreen check. It does not exercise display presentation.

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

For a separate Game Mode check, launch the signed `.app` with Finder or
`open "/path/to/PinnedScene.app"`, then enter the system full-screen mode. The
packager sets the Games category and [`LSSupportsGameMode`](https://developer.apple.com/documentation/bundleresources/information-property-list/lssupportsgamemode)
for macOS 26 and later. The app targets macOS 14.
Record the actual Game Mode state via the menu or Metal Performance HUD before
comparing physical runs. If it isn't observed, record that as unknown; the
plist shows eligibility, not activation. Keep this check separate from
direct-executable headless tests. [Apple's Game Mode requirements](https://support.apple.com/en-asia/105118)

| macOS | Packaged headless evidence |
| --- | --- |
| 14 | Declared in the package and app plist. Runtime on macOS 14 untested. |
| 27.0.1 (arm64) | Local release build with Xcode 27.0 and Apple Swift 6.4. Relocated signature, scene inspection, deterministic objective/reset, and argument handling passed. |

For a manual keyboard-only native-window pass, exercise the displayed left/right, interact and
reset keys; compare the status text with the beacon; and resize the window to confirm wrapping and
contrast. The headless layout check does not replace that pass.

Use the available Mac to validate the packaged app and report the exact OS tested.
Only for a macOS 14 runtime claim, place that same app on a macOS 14 arm64 host, record `sw_vers` and the
executable SHA-256, verify it with `codesign --verify --strict`, then run `Scripts/check.py`
against its packaged executable from an unrelated directory. Window presentation and Metal
readbacks have their own checks.

## Upgrading a development pin

For AEGIS 0.1.0 the compatibility unit for this sample is one exact
reviewed SwiftPM revision and its resolved dependencies. No floating
version range or binary ABI is guaranteed. This sample consumes scene
schema 1, V5 panel packs and panel checkpoint version 1. Checkpoint state
belongs to the sample. Unknown versions fail closed. Keep the previous
package lock, executable, content and original state available separately.

Before replacing a public call used here, document its replacement and
migration in the engine changelog, exercise both forms when available and
retain the old pin as the rollback path. Require separate review for
removal or incompatible format changes. Do not infer compatibility from
the deployment target, package version or successful compilation.

Build the unchanged sample with each candidate in a disposable directory,
then run the following headless check against the two release products.

```sh
python3 Scripts/check.py /path/to/new/PinnedScene --previous /path/to/old/PinnedScene
```

The check exchanges only trusted products' synthetic state. Every
checkpoint is limited to 1,024 bytes with five seconds per command.
The ordinary V1 reader still rejects V2. The opt-in `--export-v2`
command translates the V1 nested state to a position in metres and a
pending or complete objective. `--restore-v1` validates the V2 transfer
and emits V1 for either product. Both read stdin and write stdout.
Keep the original until restore, camera and objective checks succeed.

The existing verification workflow builds the exact locked consumer
and runs the same sample against the candidate engine in a temporary
package. The sample manifest and lock remain unchanged. To reproduce
from the repository root after building the pinned product, run

```sh
python3 Samples/PinnedScene/Scripts/check.py Samples/PinnedScene/.build/release/PinnedScene --candidate .
```

The candidate build has a 600-second limit. This checks one public
API surface with a sample-owned transfer format. It confers no general
SDK compatibility guarantee or independent game qualification.
