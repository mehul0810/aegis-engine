# ADR 0144: Define a versioned technique-discovery contract

**Status:** Accepted for an experimental Core slice; platform and subsystem integration remain open.

## Context

The native capability report observes some OS, Metal, display, memory, and thermal facts. The quality advisor can recommend caller-measured profiles. Neither supplies one contract that separates static API/device support from changing resource availability, carries qualification evidence, and explains why a technique was selected or rejected.

Automatic selection must fail closed when facts or evidence are missing. A fallback is safe only when its own requirements and evidence match the current engine revision, workload, and hardware scope. Experimental techniques need explicit opt-in; planned techniques are never selectable.

## Decision

- Add a platform-neutral, Codable Core registry envelope with explicit schema and contract versions. Require UTF-8 JSON and bound payload size, nesting depth (64 containers), catalog count, identifiers, requirements, parameters, and every selection input. Scan JSON structure before decoding so hostile nesting is rejected independently of Foundation's recursion behavior; brackets inside quoted strings do not count.
- Keep API availability, device feature support, and dynamic resource availability in separate maps supplied by the caller.
- Qualification hardware scope is supplied by the caller from the frozen measurement configuration. A GPU marketing name is descriptive report data and cannot authorize qualified selection.
- Validate requirement names, parameter ranges, references, dependency cycles, fallback cycles, evidence values, hardware scope, and supported contract versions when constructing the catalog.
- Validate each supplied parameter against the selected technique and every dependency that declares that parameter; report declared fallback use separately from a later preferred alternative.
- Permit automatic selection only for qualified techniques whose measurement matches the current engine revision, workload, and hardware scope. Permit experimental entries only when the caller explicitly opts them in.
- Resolve declared fallbacks through the same checks and return a Codable decision with the requested and selected IDs, rejection reasons, and engine/workload provenance.
- Keep querying hardware, publishing production technique data, applying profile changes, and subsystem resource ownership outside this first slice.

## Consequences

The contract can be tested without Metal hardware and can represent unknown, unsupported, unavailable, and failed requirements distinctly. Dependency checks memoize each node in the bounded registry. Metal 4 diagnostic facts enter the hardware adapter only through an in-memory report bound to the exact `MTLDevice` instance; serialized diagnostics cannot authorize another device. The selector does not establish that any technique is qualified, integrate a renderer or residency manager, or satisfy Level 3 physical-device evidence. Integrations must preserve those boundaries and use the registry only after supplying current facts.

## Evidence

- `Sources/Core/TechniqueDiscovery.swift`
- `Tests/Unit/TechniqueCatalogTests.swift`
- `CAPABILITIES.json` capability `qualified_technique_discovery_contract`
- [Issue #132](https://github.com/mehul0810/aegis-engine/issues/132)
