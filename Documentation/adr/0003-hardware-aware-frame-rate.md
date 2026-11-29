# ADR 0003: Hardware-aware frame-rate targets

**Status:** Accepted as a project goal; implementation and validation are pending. Amends ADR 0002's single-reference framing.

**Problem and alternatives:** A single FPS target does not cover the range of Apple Silicon devices or displays. Alternatives include one fixed target everywhere or a fixed device-name table without workload validation.

**Decision:** Plan for 4K output with a target within 30–120 FPS chosen according to supported hardware and display capabilities. Retain 60 FPS on an M1 Max with 32 GB unified memory as the first reference gate. Actual device tiers and any automatic in-session adjustments require evidence from the representative route and are not yet defined. Compare native and reconstructed 4K output separately.

**Tradeoffs:** Target frame budgets range from 1000/30 ms to 1000/120 ms. A higher target may require a different internal resolution or quality setting, and a display may not support the requested output mode or refresh rate. The range is a design goal, not a guarantee of a minimum instantaneous FPS on every device.

**Performance and security:** Base decisions on measured frame pacing, GPU and CPU time, memory pressure, thermals, display capability and visible quality rather than chip names alone. Bound per-frame adaptation work and protect user preferences. Preserve existing input validation, public/private content boundaries and dependency policy.

**Validation and review triggers:** Define target tiers, transition policy, user controls, run durations and hitch criteria before calling adaptive behavior complete. Measure 30, 60 and 120 FPS budgets as applicable on actual supported devices and displays; assess transitions for oscillation, image instability and frame pacing. The current sample can request 30, 60 or 120 FPS but does not automatically select or adapt a target. Revisit tiers if the representative scene cannot meet its quality or sustained pacing requirements.
