# ADR 0006: Bounded offline static glTF compiler

## Status

Accepted for the engine lab.

## Context

The existing static mesh bootstrap path is deliberately small, but artists need a reproducible path from a common authoring format to validated engine data. A general glTF runtime would require support for transforms, accessors, texture maps, animation, and residency that the current renderer does not provide.

## Decision

Add an offline compiler for a documented static glTF 2.0 subset. It emits the already-supported V5 AEGIS-specific format: one shared vertex and index buffer, a bounded material table, and contiguous primitive submesh ranges. Keep input, embedded-buffer, table, vertex, index, and output limits explicit; reject external resources and unsupported glTF features. Preserve V1–V4 decoding and the existing single-`SceneMesh` renderer API. Reuse the existing `AegisAssets` product, benchmark executable, renderer, and CI job without adding dependencies or targets.

## Consequences

The synthetic two-material fixture can be compiled, decoded, and rendered through the Metal lab. This proves the bounded static data path and its material partitioning, not arbitrary glTF conformance, production art quality, material maps, world placement, or a complete production asset pipeline. Broader import support requires explicit renderer consumers and separate acceptance tests.
