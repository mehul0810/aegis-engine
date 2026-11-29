# First game readiness

AEGIS and the original game are separate from Sabarmati Drive. The short-term goal is to enable one representative, polished route, not to reproduce a large city or launch a general-purpose SDK.

| Milestone | Done when |
| --- | --- |
| Engine lab | Clean reproducible build; deterministic walk-to-drive route; depth and instancing on real Apple Silicon Metal; readback confirms changing pixels; engine and app compile independently. |
| Authored content path | The validated v1 layout is the first content seam. One licensed/original high-quality vehicle, character and interior can then be loaded through a documented, versioned asset pack. Validate size, counts, paths and transforms before allocating; reject malformed input; keep uploads and dynamic shader execution out. |
| Gameplay slice | One original street corner, one interior and one short objective. Show continuous interior-to-street movement, collision and camera behavior, textured/PBR assets, convincing locomotion and vehicle handling, lighting transitions, pedestrians/traffic and the objective's start, success and replay. Validate visible gameplay on the actual app. |
| Performance proof | With the same route and visibility settings, compare native 4K and 1440p internal-to-4K through MetalFX. Temporal mode requires real depth, motion vectors, jitter and reset handling; do not claim it until those exist. Inspect motion and reflections, record warmed and cold presentation intervals, GPU time, peak unified memory and thermal state. First test against a 1000/60 ms frame budget on an M1 Max with 32 GB unified memory and a display capable of 4K at 60 Hz. Other supported hardware has planned targets within 30–120 FPS, selected only after device and display validation. Define run duration, acceptable hitch policy and transition criteria before declaring any gate passed. |

## Architecture and performance rules

Keep platform, simulation, rendering, authored assets and game rules separate. Prefer one-way dependencies and data passed across explicit boundaries; add a subsystem only when the playable route requires it. Keep the reusable engine and its public-safe lab in one repository until a second consumer or independent versioning justifies a split. Keep private game content and development state separate.

Budget large asset reads and allocations; prefer immutable shared GPU resources and bounded per-frame work. Re-test with a denser repeatable scene before assuming a small scene will scale. Asset/save ingestion should be opt-in, data-only, validated and tested across malformed, missing and oversized input. Do not claim security or compatibility beyond tested behavior.

## Repeatable test procedure

1. Run the offscreen benchmark at 1280×720 and native 3840×2160 with the same compiled lab to record baseline. Warm execution and GPU timing are measured; the offscreen tool intentionally doesn't model displays or frame pacing.
2. Run the native AppKit build and repeat the route, including focus loss, entering/exiting, blocked movement and restart. Later capture native cadence with Apple's Metal Performance HUD and Instruments during a fixed warmed run.
3. Record device GPU, OS/SDK, source revision, rendering resolution, art/config version, hardware thermal state, frame-time p95/p99, peak GPU/unified allocations and observations from the same moving shots. Verify on the base target before making external performance claims.
