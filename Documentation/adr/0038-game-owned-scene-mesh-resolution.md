# ADR 0038: Game-owned scene mesh resolution

## Status

Accepted for an experimental static-asset integration slice.

## Context

`SceneDocument` contains game-owned mesh identifiers but no asset paths. `StaticMeshPack` validates one JSON or binary mesh, and `SceneSnapshotRenderer` consumes resolved `SceneRenderMesh` values. The missing link was a bounded way to load only the mesh IDs referenced by a scene without moving path policy into the document or renderer.

## Decision

Add `SceneMeshAssetCatalog` to `AegisAssets`. The consuming game provides a resolver from opaque mesh IDs to local URLs. The catalog deduplicates and sorts referenced IDs, rejects catalogs over the selected unique-mesh budget before calling the resolver, and passes the remaining aggregate source-byte allowance to the bounded reader before materializing each pack. The reader opens the final file entry with no-follow and nonblocking flags, validates the opened descriptor as a regular file, caps each input, and the catalog decodes each pack through `StaticMeshPack`. The game remains responsible for resolver path policy, including any desired root containment or ancestor-directory symlink restrictions.

The candidate consumer maps the returned assets to AegisMetal's `SceneRenderMesh` value. It does not create a Metal renderer or submit a frame. The existing remote-pinned consumer remains unchanged until a reviewed engine revision contains these APIs.

## Consequences

Games can keep path mapping and bundle layout in their own repositories while reusing the engine's bounded pack validation. Missing, unreadable, malformed, oversized, and over-budget assets fail with mesh-specific errors. Loading remains synchronous and one-shot; the game chooses when and where to run it.

This does not provide asset residency, asynchronous streaming, hot reload, or GPU rendering evidence. The source-byte budget is not a physical-memory measurement; decoded mesh memory and Metal allocations require separate budgets and profiling.
