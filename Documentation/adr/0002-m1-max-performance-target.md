# ADR 0002: Target 4K output at 60 FPS on M1 Max

**Status:** Amended by ADR 0003. The M1 Max reference gate remains a target, not a demonstrated result.

**Problem and alternatives:** The earlier target was 4K output at 30 FPS on an 8 GB original M1. The project owner chose a higher performance target for the available M1 Max with 32 GB unified memory. Alternatives include keeping the original M1 as the primary target or requiring native-resolution 4K only.

**Decision:** Target sustained 60 FPS at 4K output on M1 Max with 32 GB unified memory. Measure native 4K and upscaled-to-4K rendering separately on the same representative interactive workload; neither reconstruction nor native rendering is assumed to meet the target. Other hardware tiers and their minimum support remain to be defined.

**Tradeoffs:** The frame budget falls from 1000/30 ms to 1000/60 ms. The new machine offers a different hardware and memory envelope; the shared 32 GB is not an exclusive engine allocation. The target does not imply acceptable performance on an 8 GB M1 or an exclusive requirement for M1 Max. Native and reconstructed images may differ in quality and cost.

**Performance and security:** Validate presentation intervals, GPU time, process footprint, Metal allocations, memory pressure, thermals and image quality on physical hardware. Keep allocations and asset ingestion bounded, preserve public/private boundaries, and avoid introducing new services or dependencies for this target.

**Validation and review triggers:** This decision records intent only. The native sample can request 60 FPS; actual presentation remains to be measured. The offscreen benchmark's 30 FPS counter is a historical diagnostic, not the new gate. Define sustained run duration and acceptable hitch criteria, verify a 4K/60-capable display, compare native and reconstructed routes, and revisit the target if the representative route cannot meet both the visual and frame-pacing goals.
