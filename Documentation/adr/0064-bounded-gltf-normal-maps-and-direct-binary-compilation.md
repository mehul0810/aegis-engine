# ADR 0064 — Bounded glTF normal maps and direct binary compilation

## Context

The material renderer and `SceneMesh` already validate and consume tangent-space normal maps, but the bounded glTF/GLB importer rejected them. The importer also built its binary output through expanded V5 JSON. Repeated image references could therefore exceed the JSON size limit even when one deduplicated binary mesh fit its independent runtime limits.

## Decision

Extend only the existing one-mesh static glTF subset. Embedded PNG/JPEG `normalTexture` images use the existing linear RGBA8 path. The importer accepts `texCoord` 0 and `scale` 1; other texture coordinate sets and scales remain unsupported. This scale restriction is superseded by [ADR 0177](0177-bounded-gltf-normal-strength.md), which supports magnitudes up to one through offline channel scaling. A mapped primitive must provide a float VEC4 `TANGENT` accessor with one frame per position. `SceneMesh` remains the final authority for tangent normalization, orthogonality, handedness and per-triangle consistency. Tangents are not synthesized for normal-mapped geometry because matching a normal-map baker's tangent convention is part of the authored asset contract. Unmapped primitives may receive an unused orthogonal frame when the shared vertex layout requires tangents. The current positive-hemisphere normal-map rule still applies.

Decoded base-color bytes keep their own 384 KiB aggregate budget. Metallic–roughness and normal data share a separate 384 KiB aggregate budget, with repeated references to one embedded source decoded once. Linear samples are not color transformed. Unassociated alpha is preserved but ignored by the material calculation; a partially transparent premultiplied sample is rejected because recovering its original 8-bit channels is not lossless.

The JSON and GLB import paths now produce a validated `SceneMesh` intermediate. V5 JSON serialization still expands each material's image data and remains subject to the 768 KiB cap. Binary compilation encodes that mesh directly, allowing the binary packer to deduplicate identical images before applying the 1 MiB container and aggregate image budgets.

## Consequences

- Normal maps can now travel from a bounded embedded glTF/GLB asset through the existing material and binary pack path.
- Assets using missing or incompatible tangent data, nonzero texture-coordinate sets, non-unit normal scale, premultiplied partial-alpha data maps, or negative-Z normal samples fail explicitly.
- The binary compile route can succeed when repeated Base64 images make V5 JSON too large, but it does not add cross-mesh sharing or asset streaming.
- This work adds no general glTF scene support, tangent generator, production artist pipeline, or visual-quality claim.

## Validation

Synthetic tests cover JSON, GLB, V5 and binary normal-map round trips, unsupported normal-map conventions, linear-data alpha handling, combined linear-image budgets, and three materials sharing one image where JSON exceeds its size cap but the deduplicated binary pack fits. Metal readback remains conditional on an available device; the current host test process reports no Metal device, so visual normal-map acceptance is still open.
