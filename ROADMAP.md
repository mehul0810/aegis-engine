# Roadmap

| Gate | Outcome | Next evidence |
| --- | --- | --- |
| AI-compatible repository workflow | Coding agents work directly in a checkout from one canonical instruction source and an accurate, machine-readable capability registry. No gateway or required model service. | Verify the instruction shims, capability validator, and documented SwiftPM workflow; demonstrate a bounded agent task with exact build/test evidence before claiming broad tool compatibility. |
| Engine lab | Maintain a reproducible native renderer and a pinned game consumer. | Clean builds, visible Mac window and controls, deterministic route and offscreen readback. |
| Render and content foundation | Extend capability checks and allocation guardrails; build from the offscreen HDR and a bounded static mesh path to textured PBR material and asset tooling. | Same-frame image checks, motion and lighting review, repeatable GPU and allocation baselines. |
| First authored route | One original, polished street corner, walkable interior and convincing vehicle interaction. | Continuous play, readable feedback, camera clearance, and physical M1 measurements before adding content. |
| Production vertical slice | Grow the first game milestone toward 0.25 km², six interiors, three missions and planned traffic/pedestrian counts only after validating the preceding route. The area is a game milestone, not an engine maximum. | Stable quality and lifecycle, input and coverage checks, and sustained 4K output at 60 FPS on M1 Max with 32 GB unified memory as the first reference gate. |
| Larger world and hardware tiers | Let each game define world extent and streaming policy. Keep work bounded through per-asset, per-cell, active-set, residency and allocation budgets; choose a supported 30–120 FPS target based on measured hardware and display capabilities. | Compare multiple total world extents at a fixed active window, plus capability tiers on comparable play routes and quality budgets; validate any runtime adaptation and its transitions. |

## Current implementation state

[`CAPABILITIES.json`](CAPABILITIES.json) is the machine-readable source of truth for capability maturity, evidence, dependencies, technical debt, security risks, performance bottlenecks, hardware gaps, and the ordered implementation gates. It uses Levels 0–4; a feature must not be called production validated or release ready without the evidence required by its gate. The current engine contains useful integrated lab paths, but no capability is classified at Level 3 or Level 4.

The immediate dependency order is: (1) runtime lifecycle and resource contracts; (2) render graph and generic scene submission; (3) reusable asset/material pipeline; (4) independently validated lighting and reflections; (5) queried hardware capabilities and adaptive profiles; (6) game-configured world streaming; and (7) rigging, physics, gameplay, and clean-room AI-agent production workflows. These are engine workstreams, not ceilings on a consuming game's map size, genre, or content.

## Pending production work

1. **Runtime and submission.** Measure representative resource residency and teardown using the registered-mesh benchmark's process and device counters, then extend the ordered pass and registered mesh contracts to cover streamed resources and game-controlled views. Explicit snapshots already pair rigid box and registered-mesh poses by game-owned lifetime ID. Offscreen registered-mesh GPU projections have a numerical reference. The motion probe rejects equal-depth ties and checks sampled prior actor and depth. The offscreen mixed output adds static projection, sampled face visibility, and a matched two-command HDR resolve. Packed mixed history, exact surface ownership, and native integration remain open.
2. **Assets and lighting.** Compile and inspect an original representative vehicle or building in a pinned native consumer. Validate specular environment lighting against held-out reference cases before integrating it. Stable shadow cascades, calibrated exposure, and production temporal history remain open.
3. **Scale and frame delivery.** Verify a playable sector crossing with memory and hitch telemetry. Use representative visible captures to compare native and reconstructed output, then verify hardware tier and thermal transitions. The background and offscreen checks do not establish displayed cadence.
4. **Game SDK and agent verification.** Validate an original rigged actor in gameplay, extend reusable physics and gameplay systems, and demonstrate an independent agent building, testing, visually inspecting and packaging a separate pinned game.

## First-game integration exit test

An independent Monsoon Republic checkout must resolve its pinned engine and build without local path overrides. In its visible native window, a player must be able to roam its first authored district on foot and by car, choose a route without a scripted camera, enter and leave an authored interior, and complete and restart an objective. This game slice does not cap the extent of worlds other games can build. Verify world collision, camera, input and asset validation along that route. Publish measured frame pacing, unified memory and thermal results on the M1 Max target before calling the performance goal met. Passing the offscreen benchmark is necessary integration evidence, not this exit test.

See the [charter](Documentation/architecture/charter.md), [runtime plan](Documentation/architecture/runtime-plan.md), [renderer roadmap](Documentation/architecture/render-roadmap.md), [repository and stack standards](Documentation/development/repository-and-stack.md), and [first-game gate](Documentation/development/first-game-gate.md). No release date or finished feature is implied by the plan.
