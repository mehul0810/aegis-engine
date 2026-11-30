# ADR 0050 — Recommend quality from comparable gameplay evidence

Expose a diagnostic decision before automatic quality adaptation. A game
defines its output size, minimum quality rank and cadence, ordered list
of profiles, and a budget for checking those profiles. A higher quality
rank meets a higher visual floor. A measurement
scope identifies comparable evidence from the same route, build, and
hardware configuration. The caller owns that identity and the evidence.

A profile records its requested cadence, separate internal and output
sizes, reconstruction mode, measured p95 presentation intervals and GPU
frame time, peak physical footprint, and peak GPU bytes. Require a
matching scope and output, the game-defined visual floor, and a supported
reconstruction mode. Both p95 timings must fit the requested budget.
Reject evidence from a cooler thermal category than the current device.
Keep physical and GPU budgets separate because their memory may overlap.

The native capability report adapts the queried refresh ceiling and
MetalFX support. Intersect the game's budgets with physical memory and
the Metal working-set recommendation. Require display, GPU and known
thermal information. The working-set recommendation and installed memory
are ceilings for this adapter. They do not measure remaining capacity.

Return the first profile that passes in game preference order. A game can
inspect each candidate's typed rejection. The advisor never synthesizes
a lower setting, changes a renderer, or claims a sustained frame rate
from the p95 values. The 30, 60 and 120 FPS policy examples use synthetic
measurements. The native adapter has an M1 Max probe. A separate hardware
configuration, representative visible workloads, memory pressure telemetry
and transition policy remain open.
