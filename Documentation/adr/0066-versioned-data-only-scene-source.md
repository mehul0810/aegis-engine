# ADR 0066: Versioned data-only scene source

## Status

Accepted for an experimental first slice.

## Context

AI tools and game developers need a readable source artifact that can be validated and loaded without generating executable code. `RenderSceneSnapshot` already defines the renderer-neutral frame boundary, but the repository had no versioned source document that could construct one. A consuming game must continue to own world rules, asset catalogs, and any path policy.

## Decision

Add `SceneDocument` to `AegisCore` as a data-only JSON v1 decoder. It validates UTF-8 (including an optional UTF-8 byte-order mark) before scanning, then validates finite metre positions, `[x, y, z, w]` orientations under the explicit `orientationXYZW` key, projections, identifiers, visibility and per-view local conversion budgets before creating the existing snapshot types. A raw-byte preflight caps input at 4 MiB, nesting at eight containers, each array at 4,096 elements, each object at 32 members, and aggregate array elements plus object members at 100,000. Custom decoding enforces fixed-vector lengths and the 16-view, 4,096-instance limits before allocating the returned arrays. Snapshot logical elements remain capped at 16 MiB. The document contains opaque game-owned mesh IDs and no file paths, URLs, scripts, or implicit asset lookup.

Exercise the source from a disposable external SwiftPM consumer in the candidate-checkout CI workflow. Keep the existing exact remote-pinned consumer unchanged until an engine revision containing this API is reviewed and pinned.

## Consequences

Games and coding agents can author a small static scene in JSON and validate it through the engine's existing Core contract. Large absolute world coordinates remain supported when the game chooses a suitable local origin. The smoke checks schema loading and snapshot construction without Metal.

The API remains experimental and static. It does not load mesh files, resolve asset references, create material catalogs, stream worlds, run scripts, or prove visual quality. Future schema growth needs versioning, consumer evidence, and dedicated security and performance checks.
