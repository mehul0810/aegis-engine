# Standalone pinned AEGIS scene

Copy this directory to a separate checkout or working directory. It is a complete SwiftPM sample
with one exact GitHub dependency and no local path overrides. The two original synthetic panels
are bundled V5 material fixtures. The versioned JSON file describes the camera and mesh placement.

```sh
swift package resolve
swift build -c release
swift run -c release PinnedScene --inspect
swift run -c release PinnedScene --play-check
swift run -c release PinnedScene --play-render-check
python3 Scripts/check.py "$(swift build -c release --show-bin-path)/PinnedScene"
swift run -c release PinnedScene --window-smoke
```

`--inspect` validates bundled scene and asset data and prints JSON without requesting a Metal device
or window. `--window-smoke` asks for three presentation callbacks from a background window and
requires a native macOS graphics session. Run without arguments for the panel challenge. Use D
or the right arrow to move toward the amber marker, press E near it to turn it green, and press R
to restart. A or the left arrow moves in the other direction.

`--play-check` drives the same game update with a fixed input sequence without creating a window
or requesting a GPU. It reports early action rejection, movement, objective completion and reset.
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

This path uses the macOS SwiftPM resource accessor to locate app resources. It has been verified
with Apple Swift 6.4 on macOS 27.0.1. A relocated bundle passed the objective readback with the
original build directory out of the way. In the same session, both packaged and standalone
background probes completed GPU work but received only zero presentation timestamps. Packaged
visible presentation, older build toolchains, and older macOS versions still need verification. Developer ID signing, notarization, distribution, and production art remain open.
