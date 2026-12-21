# Clean-room AEGIS game consumer

This small headless game package checks that a separate SwiftPM project can pin and import the public `AegisCore` product without a local path override. Its scene is structured source authored in this consumer; it uses no private game data or third-party assets.

The exact engine revision is recorded in `Package.swift` and `Package.resolved`. Before using an engine API, inspect that revision's `CAPABILITIES.json` and follow the evidence and limitations for the capability. The fixture currently uses the experimental street simulation API; it is an integration check, not a stable SDK promise or a general game template.

From the repository root, validate the pin and run the route:

```sh
python3 Scripts/test-clean-room-consumer.py
swift run -c release --force-resolved-versions --package-path Examples/CleanRoomGame CleanRoomGame
python3 Scripts/run-clean-room-candidate.py
```

The first two commands verify and run the exact remote pin recorded in the package lockfile. The final command copies the route source and a separate scene-and-asset probe into a temporary package and builds them against the current checkout. It catches candidate API breakage, runs the deterministic enter-vehicle route, loads `scene-v1.json`, resolves its game-owned mesh ID through `AegisAssets`, adapts the mesh to AegisMetal's renderer input, and checks same-frame GPU readback when Metal is available. Both executables emit bounded JSON reports, with failures reported on standard error. The triangle readback is an API integration check and does not measure graphics quality; pass `--require-metal` for a local run that must render.

To generate a new package and change the goal through a validated scene
marker or save and resume a regional delivery, follow the [headless driving recipe](../../Documentation/development/clean-room-recipe.md).
The generator keeps this package's original remote pin intact.
