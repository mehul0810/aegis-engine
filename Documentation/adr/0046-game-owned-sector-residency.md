# ADR 0046 — Reconcile a game-owned sector window

A game defines which sectors exist, how they connect, and what each contains.
The engine needs a bounded resident set before it needs a general loader.
A global manifest would couple residency to the amount of authored content.

`WorldSectorWindow` accepts only the desired resident set and a synchronous
game-owned loader. Each request names a sector, its absolute `WorldPosition`,
and its declared resident bytes. The game provides three limits for the window,
covering sector count, bytes per sector, and total resident bytes. Requests
are validated before calling the loader. A resident ID keeps the same origin
and cost until eviction. Sector origins convert relative to the game's
chosen local origin and local axis budget.

Evict departing payloads before loading replacements to avoid overlapping
the old and new logical budgets. A failed load keeps retained sectors and
any completed loads. Retry reconciles the same request without loading those
sectors again. Invalid requests leave the previous resident set intact.
Games with mandatory content should check that the needed sector is resident
before advancing simulation. The window accounts for declared ownership.
Loader scratch space, GPU allocations, caller-retained copies, and OS memory
pressure require separate accounting.

Run `aegis-benchmark --world-window-check` for a headless traversal of 500 m
and 500 km synthetic routes. The game discovers adjacent sectors in constant
work per step, and both routes peak at three sectors and 384 logical bytes.
The fixture checks continuity at a floating-origin boundary. Its results
do not establish physical process memory, async streaming latency,
simulation stability, visible traversal, or a game size limit.

## Rendered boundary reference

Run `aegis-benchmark --world-crossing-check` on a Metal device. Four serial
256 × 256 readbacks separate a 0.5 m scripted move, a simulation-origin
change at a fixed pose, and an eviction plus load of offscreen sectors at
that pose. The fixture converts local placements into a player-relative GPU
frame before submission. Two shared mesh resources supply PBR floor and
marker geometry. The lab's static background is behind the camera.

On the M1 Max, the rebase and set change produced zero changed pixels at
the same pose, while movement changed 3,827 pixels. Three resident sector
handles charged six logical bytes; the two shared meshes were accounted
separately at 1,120 logical bytes. GPU allocations, loader scratch, and
process footprint are outside those counts.

The direct rebase trial that submitted shifting sector-local coordinates to
the PBR shader changed 548 pixels at the fixed pose. A legacy-box trial
changed 30,148 pixels and used procedural grain seeded from its local
position. The passing player-relative fixture does not establish continuity
of legacy procedural grain, world-space material patterns, shadow maps,
temporal history, collision, or window presentation.
