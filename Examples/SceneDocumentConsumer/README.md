# Candidate scene-document consumer

This source and fixtures are copied into a disposable SwiftPM package by `Scripts/run-clean-room-candidate.py`. The generated package depends on the current checkout and proves that an external executable can read a versioned JSON scene into `AegisCore`, load its game-owned mesh ID through `AegisAssets`, adapt the result to AegisMetal's `SceneRenderMesh` value, and submit the scene to `SceneSnapshotRenderer`. On a Metal-capable host it copies the same-frame output to CPU memory and reports geometry-pixel count, output checksum, draw count, and target allocation. The game source owns the ID-to-bundle-URL mapping.

The checked-in source is not part of the exact remote-pinned `Examples/CleanRoomGame` package. These APIs must first appear in an explicitly reviewed AEGIS revision before a consuming game's remote pin can use them. The probe is headless and uses one small game-owned triangle as an API integration fixture; it is not a playable game or graphics-quality result. Metal-less hosts can still verify scene and asset loading. Add `--require-metal` when the host must complete the GPU readback.

On the candidate checkout, `--require-metal` also checks a revision- and fixture-bound technique receipt. The engine-owned synthetic consumer uses `TechniqueCatalog` to select screen-space LOD, submits that choice through `SceneSnapshotRenderer`, and identifies the executed level from distinct-color GPU readback. It then marks the LOD resource unavailable, verifies full-detail fallback was rendered, and rejects a deliberately mismatched selected/observed receipt. This is candidate integration evidence only; it is not the independent production-consumer gate or a Level 3 qualification record. The separately pinned `CleanRoomGame` comparison remains its own CI step.

The same consumer runs a synthetic, game-owned segment lifecycle check. It visits eight segment centers from 0 to 999,999,999 in a virtual world of one billion 128 m segments. On each entry it decodes the bundled static scene template and loads its referenced mesh through SceneMeshAssetCatalog; it retains active records and releases records outside the next window. Each frame snapshot holds at most three adjacent instances and uses the camera's absolute position as its view origin. The example applies a 64 KiB encoded source limit and a 1 MiB logical payload limit per sector, with aggregate active-window budgets of 192 KiB source and 3 MiB logical payload. The 2026-11-30 candidate run loaded and released 12 records, peaked at 3,336 source bytes and 2,394 logical scene-plus-mesh bytes across active records, and used 752 snapshot logical bytes. These fixture counters do not measure physical memory or establish a general streaming system. The distant checkpoints are discontinuous; collision, navigation, and traversal continuity remain unverified.

On this Mac, run the full local consumer check with:

```sh
python3 Scripts/run-clean-room-candidate.py --require-metal
```

The 2026-11-30 M1 Max candidate run completed a 320×180 frame with one instance and one draw, changed 1,485 pixels from the clear color, allocated 507,904 target bytes, and returned checksum `0bd9dbb6b9d56cf5`. This is a same-frame API integration check for the triangle fixture; it does not validate production materials, visible presentation, or photorealistic quality.

The subsequent candidate run on this checkout passed the route, scene/asset load, and synthetic segment-window checks. Its process reported no Metal device, so the GPU frame was skipped; use `--require-metal` when a run must fail without a GPU readback.
