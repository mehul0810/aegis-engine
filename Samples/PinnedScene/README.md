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
when the objective completes and byte-identical pixels after reset.

Edit `Sources/PinnedScene/Fixtures/scene.json` to change the camera or the placement of the two
bundled assets, then rebuild. The source accepts only its two named asset slots. Use the engine's
validation and mesh resource APIs directly when building a game with its own data contract.

This sample demonstrates game-owned updates and a tested objective in a separate source package.
App bundling and production art remain open.
