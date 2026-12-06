# ADR 0144: Define a versioned technique-discovery contract

**Status:** Accepted for an experimental Core slice; platform and subsystem integration remain open.

## Context

The native capability report observes some OS, Metal, display, memory, and thermal facts. The quality advisor can recommend caller-measured profiles. Neither supplies one contract that separates static API/device support from changing resource availability, carries qualification evidence, and explains why a technique was selected or rejected.

Automatic selection must fail closed when facts or evidence are missing. A fallback is safe only when its own requirements and evidence match the current engine revision, workload, and hardware scope. Experimental techniques need explicit opt-in; planned techniques are never selectable.

## Decision

- Add a platform-neutral, Codable Core registry envelope with explicit schema and contract versions. Bound JSON payload size, structural depth and token count before decoding, catalog count, identifiers, requirements, parameters, and every selection input.
- Keep API availability, device feature support, and dynamic resource availability in separate maps supplied by the caller.
- Represent device and command-queue requirements separately from API and feature requirements. Validate requirement names, parameter ranges, references, dependency cycles, fallback cycles, evidence values, hardware scope, and supported contract versions when constructing the catalog. A qualified entry must include qualification evidence.
- Permit automatic selection only for qualified techniques whose measurement matches the current engine revision, workload, and hardware scope. Permit experimental entries only when the caller explicitly opts them in.
- Resolve declared fallbacks through the same checks and return a Codable decision with the requested and selected IDs, rejection reasons, selection reason, and engine/workload/hardware provenance. Distinguish an alternate caller preference from a declared fallback.
- Keep querying hardware, publishing production technique data, applying profile changes, and subsystem resource ownership outside this first slice.

## Consequences

The contract can be tested without Metal hardware and can represent unknown, unsupported, unavailable, and failed requirements distinctly. Dependency checks memoize each node in the bounded registry. The Core JSON-shape scanner is shared with asset decoders; the technique registry uses 1 MiB, depth-16, and 250,000-token limits before decoding. Metal 4 diagnostic facts enter the hardware adapter only through an in-memory report bound to the exact `MTLDevice` instance; serialized diagnostics cannot authorize another device. The contract is currently schema version 3. It does not establish that any technique is physically qualified, integrate an actuator or residency manager, or satisfy Level 3 device evidence. Integrations must preserve those boundaries and use the registry only after supplying current facts.

## Evidence

- `Sources/Core/TechniqueDiscovery.swift`
- `Tests/Unit/TechniqueCatalogTests.swift`
- `CAPABILITIES.json` capability `qualified_technique_discovery_contract`
- [Issue #132](https://github.com/mehul0810/aegis-engine/issues/132)
