# AEGIS project charter

AEGIS is an original, native ARM64 engine for Apple Silicon. Monsoon Republic, the first offline single-player consumer, owns all game rules, content, narrative and production assets separately.

| ID | Objective |
| --- | --- |
| OBJ-01 | Native ARM64 on Apple Silicon. |
| OBJ-02 | Cinematic, photorealistic realtime rendering. |
| OBJ-03 | Adapt 30–120 FPS requests to the active OS, device, display and workload. Qualify results per configuration and track sustained 4K/60 on M1 Max 32 GB as a reference goal. |
| OBJ-04 | Support sophisticated open-world game systems. |
| OBJ-05 | Secure, modular, independently testable subsystems. |
| OBJ-06 | Scale world size without proportional runtime work. |
| OBJ-07 | Reusable foundation for multiple games. |
| OBJ-08 | Native world-building, asset-processing and profiling tools. |
| OBJ-09 | Automated quality gates. |
| OBJ-10 | Optimize for capabilities across supported Apple hardware. |

## Constraints

- No complete third-party engine, Rosetta or graphics translation layers.
- No permanent placeholder art in completed gameplay milestones; label engineering fixtures honestly.
- No game-specific coupling in the reusable engine.
- Bound allocations, asset ingestion and per-frame workloads. Validate and test security-sensitive paths.
- No performance claims without physical device measurements; do not expand the playable world until the current one passes.
- Selectively reuse licensed, mature components if compatibility, security, upkeep and measured performance justify adoption.

| Capability | First vertical slice target | Long-term design target |
| --- | --- | --- |
| Playable area | 0.25 km² | 64+ km² |
| Buildings / accessible interiors | 25–40 / 6 | Thousands / hundreds |
| Registered entities | 10,000 | 1,000,000+ |
| Active pedestrians / vehicles | 30–50 / 15–25 | Hundreds of each |
| Drivable vehicle types | 5 | 100+ |
| Main missions | 3 | 100+ |
| Games | 1 | Multiple |
| Mode | Offline single player | Optional multiplayer |
| Hardware | Available Apple Silicon Mac with a measured OS and display profile | Capability-based profiles with independent evidence for each supported configuration |

The 0.25 km² first-slice area and 64+ km² long-term goal are game milestones, not engine size limits. Each game defines its total world extent and world partitioning. The engine should not enforce a global map-area or coordinate maximum; it should bound individual inputs, cells/sectors, active work, residency, and allocations so large worlds can be streamed within game-selected hardware budgets.

Targets are not results. First unlock a single authored street-to-interior route, then expand toward the stated vertical slice only after its visual, gameplay, hardware and resource checks. Registered, active, dormant and streamed-out entity counts must be reported separately. The current bundled `StreetPack` is a lab-only format with a 256 m footprint cap and ±1,024 m coordinate bound; these limits do not apply to a general engine world API.

## Governance

| Principle | Enforcement |
| --- | --- |
| Modularity and extensibility | Acyclic dependencies, controlled public APIs, versioned data contracts. |
| Performance and scalability | Frame and memory budgets, repeatable benchmarks, spatial partitioning, bounded work and stress tests. |
| Security and reliability | Threat modeling, validation, static analysis, sanitizers and fuzzing as applicable; lifecycle and recovery tests. |
| Maintainability and testability | Document decisions, keep code reviewable, use automated checks and dependency injection where appropriate. |
| Accessibility | Configurable controls, accessible UI and usability tests. |
| Native optimization | Metal/Instruments profiling and capability detection, not chip names alone. |

An ADR is required for significant decisions. Record the problem, alternatives, decision, tradeoffs, performance and security implications, validation evidence, and conditions for reconsidering. Do not add abstractions solely for speculative reuse.
