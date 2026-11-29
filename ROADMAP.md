# Roadmap

| Gate | Outcome | Next evidence |
| --- | --- | --- |
| Engine lab | Maintain a reproducible native renderer and a pinned game consumer. | Clean builds, visible Mac window and controls, deterministic route and offscreen readback. |
| Render and content foundation | Extend capability checks and allocation guardrails; build from the offscreen HDR and a bounded static mesh path to textured PBR material and asset tooling. | Same-frame image checks, motion and lighting review, repeatable GPU and allocation baselines. |
| First authored route | One original, polished street corner, walkable interior and convincing vehicle interaction. | Continuous play, readable feedback, camera clearance, and physical M1 measurements before adding content. |
| Production vertical slice | Grow to the chartered 0.25 km², six interiors, three missions and planned traffic/pedestrian counts only after validating the preceding route. | Stable quality and lifecycle, input and coverage checks, and sustained 4K output at 60 FPS on M1 Max with 32 GB unified memory as the first reference gate. |
| Larger world and hardware tiers | Stream an expanded world with bounded runtime work; choose a supported 30–120 FPS target based on measured hardware and display capabilities. | Compare different world sizes and capability tiers with comparable play routes, quality and budgets; validate any runtime adaptation and its transitions. |

## Small-map engine exit test

An independent Monsoon Republic checkout must resolve its pinned engine and build without local path overrides. In its visible native window, a player must be able to roam a small authored district on foot and by car, choose a route without a scripted camera, enter and leave an authored interior, and complete and restart an objective. Verify world collision, camera, input and asset validation along that route. Publish measured frame pacing, unified memory and thermal results on the M1 Max target before calling the performance goal met. Passing the offscreen benchmark is necessary integration evidence, not this exit test.

See the [charter](Documentation/architecture/charter.md), [runtime plan](Documentation/architecture/runtime-plan.md), [renderer roadmap](Documentation/architecture/render-roadmap.md), [repository and stack standards](Documentation/development/repository-and-stack.md), and [first-game gate](Documentation/development/first-game-gate.md). No release date or finished feature is implied by the plan.
