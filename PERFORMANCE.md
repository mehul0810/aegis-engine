# Performance

The first-game target is 4K output at a sustained 30 fps on a base M1 (33.33 ms presentation budget), not an achieved claim. Record native 4K and upscaled results separately; compare the same route, assets and settings.

Use the GPU benchmark as a repeatable offscreen smoke test. Measure p50/p95/p99, hitches, memory, and thermals in a visible, warmed native run before claiming playable performance. Record the commit, Mac model, toolchain, resolution, and workload for comparisons. See the [first-game gate](Documentation/development/first-game-gate.md).
