# ADR 0071: scene mesh logical payload budget

**Status:** accepted for the experimental scene-document consumer path.

## Context

`SceneMeshAssetCatalog` already bounds the number of unique mesh packs and their aggregate source bytes. Source bytes do not describe the logical bytes retained by the decoded mesh arrays and texture pixels, so a consumer could not apply a separate aggregate catalog-content limit.

## Decision

`SceneMesh.logicalByteCount` reports this process architecture's strides for vertex, index, material, and submesh elements plus decoded RGBA texture byte counts. It is not a cross-platform serialized-size metric. `SceneMeshAssetCatalog` sums that value for its retained assets and enforces a configurable `maximumAggregateLogicalBytes`.

The standard budget is 128 MiB. The configurable hard limit is 1 GiB. Existing source-compatible budget initializers default this new field to the hard limit; callers that need the standard preset should use `.standard` or pass a lower logical limit explicitly.

The count excludes unused `Array` capacity, collection descriptors outside the counted element strides, allocator overhead, temporary source and decoder storage, renderer staging, Metal resources, and driver allocations. The catalog checks the aggregate after each individually bounded pack is decoded and before it retains the new mesh. A rejected pack can therefore contribute one pack's bounded temporary decode peak. This is a logical content limit, not physical memory accounting or a residency manager.

## Alternatives

- **Infer all memory use from source bytes:** rejected because source and decoded mesh payload are separate quantities and the catalog did not expose either decoded total or a decoded-content budget.
- **Claim complete resident or peak memory:** rejected because allocator capacities, decoder temporaries, and GPU resources are not measured by this increment.
- **Add a global engine memory manager:** deferred until multiple subsystems need a shared ownership and accounting contract.

## Consequences

- A scene catalog exposes `logicalByteCount` and can reject aggregate decoded payload above the selected limit.
- The default standard catalog has a separate 128 MiB retained logical payload cap, while existing custom initializers keep their previous acceptance behavior unless they opt into a smaller value.
- The current single-pack decode remains bounded by the static-mesh pack format, but the aggregate logical limit does not cap the transient peak while one pack is decoded.
- Physical CPU usage, GPU residency, memory pressure, and streaming remain unverified and require separate measurement.

## Validation

Regression coverage checks the logical byte formula for geometry and texture pixels, catalog aggregation, and rejection above the configured aggregate limit. Repository Swift tests, the release build, capability checks, and clean-room candidate path are required for this source increment. None of these checks proves physical-memory or GPU-residency bounds.

## Reconsider when

Profile representative game-owned packs to compare logical counts with allocator and process memory. If residency, staging, or asynchronous loading needs a shared accounting contract, design that separately with measured ownership and lifetime behavior.
