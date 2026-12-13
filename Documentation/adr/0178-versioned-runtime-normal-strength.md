# ADR 0178: versioned runtime normal strength

**Status:** accepted for the experimental static mesh formats.

## Context

[ADR 0177](0177-bounded-gltf-normal-strength.md) allowed glTF `normalTexture.scale` only in `[-1, 1]` by baking the scale into RGBA8 texels. The [glTF 2.0 material normal texture contract](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#material-normaltextureinfo) defines a scalar with default `1` and scales tangent X/Y before normalization. It does not define a numeric range. Baking also quantizes the normal map and creates duplicate decoded images for different strengths.

## Decision

Store a finite Float `normalScale` on `SceneMesh.Material`, defaulting to `1`. A non-default scale requires a normal map. The offline static glTF compiler preserves decoded normal pixels and converts the authored scalar to Float; values outside finite Float range remain unsupported.

The compiler emits JSON V6 and sectioned `AEGISMSH` binary V3. V1–V5 JSON and binary V1–V2 remain readable with an implicit scale of one. The compact `AEGMSHBN` writer emits V2 only when a non-default scale needs storage; its V1 decoder and default-only output remain unchanged.

Both renderers multiply decoded tangent X/Y by the material scale and normalize before lighting. Normalize by the largest component first, so finite high strengths do not overflow a squared-length calculation. The opt-in discrete normal-distribution shader applies the same material value to each selected tangent direction.

## Consequences

- Normal strengths below zero, at zero, above one, and up to finite Float range no longer clip or alter source texture pixels.
- Materials that share the same source image can share one decoded texture regardless of normal strength.
- The data model and binary material records grow; pack versions change while older readers remain supported by AEGIS.
- This remains a bounded static glTF subset. It does not add other UV sets, tangent generation, emissive or occlusion channels, arbitrary glTF extensions, authored-scene validation, or production asset qualification.
- Specular image lighting remains experimental until its frozen held-out HDR gate passes.

## Validation

Compiler tests cover deterministic JSON/GLB output, raw normal pixel preservation, negative/zero/sub-unit/above-unit/maximum-finite Float scales, out-of-Float-range rejection, and JSON plus both binary round trips. Security tests cover legacy binary decoding and finite material validation. On an Apple M1 Max, the Metal readback fixture confirmed that zero strength and maximum-finite strength each changed more than 25 output pixels versus default strength. The full Swift suite passed 372 tests with three opt-in diagnostics skipped; the release build, six-source Metal compile, ADR/capability validators, static-mesh preflight, and synthetic `--material-check` benchmark also passed. That 1280×720 benchmark times different scalar/mapped material paths; it does not isolate normal-scale cost. No authored production material, visible consumer presentation, 4K route, or sustained performance result is established.

## Reconsider when

The material parameter becomes part of a shared versioned material registry or a compressed/streamed texture format replaces the current single-mesh RGBA8 container. Keep the Float bound explicit unless a higher-precision runtime representation is introduced and independently tested.
