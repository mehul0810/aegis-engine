# ADR 0004: Isolated camera-continuity prototype

**Status:** Experimental, independently tested; not integrated into rendering or gameplay.

**Problem and alternatives:** The existing stateless target-to-eye clip can switch abruptly to its fallback and lose the player from view. Considered smoothing that switch, a general camera framework, and an isolated bounded candidate solver. Straight interpolation can cross an occluder; a general framework would exceed the current consumer boundary.

**Decision:** Add an opt-in `AegisCore` value type with a consumer-supplied axis-aligned visibility proxy, explicit previous-eye state, elapsed-time clamp, bounded candidates, conservative 2D wall and 3D box sweeps, and typed tracking, blocked, no-initial-view and invalid-input outcomes. A caller must explicitly reset state on route resets and mode changes. Existing render and host paths remain unchanged.

**Tradeoffs:** The prototype matches the lab's 60-degree vertical field of view and 0.08–140 m depth range; it samples 27 proxy points rather than proving the full silhouette visible. Nine candidates and waypoints are not exhaustive, and a documented synthetic case has a valid farther eye outside the search. Initial unseeded placement may differ from a prior camera; mid-session callers must validate the prior eye with `seed`. A blocked outcome may hold a collision-free eye without the proxy samples remaining visible.

**Performance and security:** Configuration caps walls at 128 and camera occluders at 64; proxy coordinates, positions, aspect ratio, anticipation and speed are bounded. Per-update candidate and proxy sampling work is bounded, but the cost under real game workloads has not been measured. No private content, dependency or runtime integration is introduced.

**Validation and review triggers:** Synthetic tests cover entry and exit, motion bounds, sweeps, sampled visibility, reset, invalid inputs, rejected seeds, no initial view, blocked fallback and known search gaps. Before integration, validate frame-time accounting, lifecycle handling, real-scene image visibility and per-frame cost; rerun the private route in both directions. Reconsider fixed field of view, sample density and search strategy when a real consumer requires different camera or geometry contracts.
