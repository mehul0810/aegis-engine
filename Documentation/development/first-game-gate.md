# First game readiness

AEGIS and the original game are separate from Sabarmati Drive. The short-term goal is to enable one representative, polished route, not to reproduce a large city or launch a general-purpose SDK.

| Milestone | Done when |
| --- | --- |
| Engine lab | Clean reproducible build; deterministic walk-to-drive route; depth and instancing on real Apple Silicon Metal; readback confirms changing pixels; engine and app compile independently. |
| Authored content path | The validated v1 layout is the first content seam. One licensed/original high-quality vehicle, character and interior can then be loaded through a documented, versioned asset pack. Validate size, counts, paths and transforms before allocating; reject malformed input; keep uploads and dynamic shader execution out. |
| Gameplay slice | One original street corner, one interior and one short objective. Show continuous interior-to-street movement, collision and camera behavior, textured/PBR assets, convincing locomotion and vehicle handling, lighting transitions, pedestrians/traffic and the objective's start, success and replay. Validate visible gameplay on the actual app. |
| Performance proof | Qualify the authored route on the available Mac at the declared output and cadence. The M1 Max 32 GB reference goal is 3840×2160 at 60 fresh FPS on a suitable display. Allow qualified reconstruction and adaptive internal resolution, with native 4K as a separate control. Record actual dimensions and presentation cadence, image quality in motion, CPU/GPU timing, thermal state and separate memory readings. The separate 8 GiB game-process profile and base M1 4K/30 profile apply when those specific claims are made. Qualify other claims only for the OS, device, display and workload actually tested. Agree on duration, quality floor, hitch and transition thresholds before testing. See [performance targets](../../PERFORMANCE.md) and the [current capture contract](physical-mac-performance-capture.md). |

The [service counter pickup route](reference-route.md) defines the proposed gameplay beats and the first headless doorway checkpoint.

## Architecture and performance rules

Keep platform, simulation, rendering, authored assets and game rules separate. Prefer one-way dependencies and data passed across explicit boundaries; add a subsystem only when the playable route requires it. Keep the reusable engine and its public-safe lab in one repository until a second consumer or independent versioning justifies a split. Keep private game content and development state separate.

Budget large asset reads and allocations; prefer immutable shared GPU resources and bounded per-frame work. Re-test with a denser repeatable scene before assuming a small scene will scale. Asset/save ingestion should be opt-in, data-only, validated and tested across malformed, missing and oversized input. Do not claim security or compatibility beyond tested behavior.

## Repeatable test procedure

1. Run the offscreen benchmark at 1280×720 and native 3840×2160 with the same compiled lab to record baseline. Warm execution and GPU timing are measured; the offscreen tool intentionally doesn't model displays or frame pacing.
2. Run the native AppKit build and repeat the route, including focus loss, entering/exiting, blocked movement and restart. Later capture native cadence with Apple's Metal Performance HUD and Instruments during a fixed warmed run.
3. Record device GPU, OS/SDK, source revision, rendering resolution, art/config version, hardware thermal state, frame-time p95/p99, peak GPU/unified allocations and observations from the same moving shots. Limit external performance claims to the tested OS, device, display and workload. Verify the physical base M1 separately before claiming its profile.

### Resource readings during a presentation capture

Close a native street session started with `--record-presentation OUTPUT_FILE` to print memory and thermal readings alongside the interval summary. The host samples after renderer startup, at most once per second while recording drawable submissions, and once at close before renderer teardown. Keep the console summary with the interval file. The file still contains one presentation interval in milliseconds per line and works with `Scripts/analyze-frame-intervals.py`.

The summary reports the highest sampled process physical footprint and Metal device allocation separately because they can overlap on unified memory. It also reports the initial, highest sampled and final thermal state, plus the number of missing footprint reads. Brief peaks between samples can be missed. Sampling during submission stops when the interval recorder reaches its limit. Use the fixed-dimension, callback and exclusion counts in the same summary before accepting a run as display evidence.

A game that owns its Metal window can use `NativePresentationCapture` from `AegisPlatform`. Create it with the rendering device at startup, call `observe(_:startsSegment:)` before presenting each recorded drawable, and call `finish()` before teardown. Pass `startsSegment: true` on the first submission after a pause to drop the interval that crosses the pause and mark the capture incomplete. Log the returned summary and call `writeIntervals(to:)` on the report. A report can be saved to a new path if the first write fails. It refuses to overwrite an existing file. See [ADR 0075](../adr/0075-native-presentation-capture.md).

## Camera rejection diagnostics

Set `diagnosticsEnabled: true` in `StreetCameraContinuityOptions`. Offscreen consumers can read
`StreetRenderer.cameraDiagnostic` immediately after an encode attempt. Native hosts can pass
`cameraDiagnosticCaptured:` to `NativeStreetApp.run` or `probeWindow`. The callback runs on the main
actor after an encode attempt with at least one rejection or a held eye. It can run before Metal submission
and is not a presentation event. Keep any consumer-side recording bounded.

Each snapshot contains up to 16 rejected candidates or aim attempts, the number omitted, and the final
held eye and bounded aim when applicable. A hold can still pass all sampled visibility checks. The stage,
eye, target and first failed check describe the solver's tested proposal. Frustum or movement failures
have no obstacle identity. Obstacles use zero-based indices in `StreetLayout.pedestrianObstacles` or in the
array used to construct `CameraOccluders`. For a room, the wall array follows the layout's building order
and the room's public `walls` ordering. There are no persistent authored wall or volume IDs in these
inputs, so treat the indices as stable only for an unchanged layout and volume order. Reset, driving,
legacy use, and attempts that do not resolve the walking camera clear or omit the snapshot.
