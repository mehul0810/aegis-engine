# Roadmap

| Gate | Outcome | Next evidence |
| --- | --- | --- |
| AI-compatible repository workflow | Coding agents work directly in a checkout from one canonical instruction source and an accurate, machine-readable capability registry. No gateway or required model service. | Verify the instruction shims, capability validator, and documented SwiftPM workflow; demonstrate a bounded agent task with exact build/test evidence before claiming broad tool compatibility. |
| Engine lab | Maintain a reproducible native renderer and a pinned game consumer. | Clean builds, visible Mac window and controls, deterministic route and offscreen readback. |
| Render and content foundation | Extend capability checks and allocation guardrails; build from the offscreen HDR and a bounded static mesh path to textured PBR material and asset tooling. | Same-frame image checks, motion and lighting review, repeatable GPU and allocation baselines. |
| First authored route | One original, polished street corner, walkable interior and convincing vehicle interaction. | Continuous play, readable feedback, camera clearance, and physical M1 measurements before adding content. |
| Production vertical slice | Grow the first game milestone toward 0.25 km², six interiors, three missions and planned traffic/pedestrian counts only after validating the preceding route. The area is a game milestone, not an engine maximum. | Stable quality and lifecycle, input and coverage checks, and sustained 4K output at 60 FPS on M1 Max with 32 GB unified memory as the first reference gate. |
| Larger world and hardware tiers | Let each game define world extent and streaming policy. Keep work bounded through per-asset, per-cell, active-set, residency and allocation budgets; choose a supported 30–120 FPS target based on measured hardware and display capabilities. | Compare multiple total world extents at a fixed active window, plus capability tiers on comparable play routes and quality budgets; validate any runtime adaptation and its transitions. |

## First-game integration exit test

An independent Monsoon Republic checkout must resolve its pinned engine and build without local path overrides. In its visible native window, a player must be able to roam its first authored district on foot and by car, choose a route without a scripted camera, enter and leave an authored interior, and complete and restart an objective. This game slice does not cap the extent of worlds other games can build. Verify world collision, camera, input and asset validation along that route. Publish measured frame pacing, unified memory and thermal results on the M1 Max target before calling the performance goal met. Passing the offscreen benchmark is necessary integration evidence, not this exit test.

See the [charter](Documentation/architecture/charter.md), [runtime plan](Documentation/architecture/runtime-plan.md), [renderer roadmap](Documentation/architecture/render-roadmap.md), [repository and stack standards](Documentation/development/repository-and-stack.md), and [first-game gate](Documentation/development/first-game-gate.md). No release date or finished feature is implied by the plan.
