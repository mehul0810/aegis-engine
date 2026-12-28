# ADR 0023: Bounded offline static glTF compiler

## Status

Accepted for the engine lab.

## Context

The existing static mesh bootstrap path is deliberately small, but artists need a reproducible path from a common authoring format to validated engine data. A general glTF runtime would require support for transforms, accessors, texture maps, animation, and residency that the current renderer does not provide.

## Decision

Add an offline compiler for a documented static glTF 2.0 subset. It emits the already-supported V5 AEGIS-specific format: one shared vertex and index buffer, a bounded material table, and contiguous primitive submesh ranges. Keep input, embedded-buffer, table, vertex, index, and output limits explicit; reject external resources and unsupported glTF features. Preserve V1–V4 decoding and the existing single-`SceneMesh` renderer API. Reuse the existing `AegisAssets` product, benchmark executable, renderer, and CI job without adding dependencies or targets.

## Consequences

The synthetic two-material fixture can be compiled, decoded, and rendered through the Metal lab. This proves the bounded static data path and its material partitioning, not arbitrary glTF conformance, production art quality, material maps, world placement, or a complete production asset pipeline. Broader import support requires explicit renderer consumers and separate acceptance tests.

## Optional POSITION bounds (#6)

The static glTF and GLB compiler accepts a pair of three-component
`min` and `max` arrays on a FLOAT VEC3 POSITION accessor. Both may
still be omitted for legacy inputs. Each component must equal the
corresponding extremum of all decoded positions after Float32 rounding,
including a constant axis. Validate in source space before conversion.
Do not use metadata for allocation, culling or pack bounds. Partial pairs,
inaccurate extrema and bounds on other semantics remain unsupported.

Run `python3 Scripts/test-static-gltf-compiler.py .build/release/aegis-benchmark`
after a release build. Require seven malformed cases to fail without an
output and both bounded formats to reproduce the original pack byte for
byte. This adds a linear scan only for annotated positions, with constant
extra space per accessor. Existing ingestion and mesh budgets still apply.

## Exporter labels (#6)

A scene, node, mesh or material may include a `name` string of at most
255 UTF-8 bytes without control characters. Discard it at the object
boundary. Names may repeat and never identify resources or enter the
pack, diagnostics or filesystem. Other object allowlists are unchanged.

Compare the direct `--compile-static-glb-binary` result for the engine
storefront against the corresponding normalized `--compile-static-gltf-binary`
result. Require identical output from each export. This covers the
single-mesh Blender fixture with the supported material fields. It does
not add arbitrary Blender scene import or change existing export pins.
