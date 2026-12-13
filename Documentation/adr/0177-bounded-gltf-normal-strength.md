# ADR 0177: bounded glTF normal-map strength

**Status:** accepted for the experimental static glTF/GLB compiler.

**Superseded:** The bounded baking decision below was replaced by [ADR 0178](0178-versioned-runtime-normal-strength.md), which stores normal strength as a versioned runtime material parameter. This record preserves the earlier decision and its validation history.

## Context

The importer preserved linear tangent-space normal pixels but accepted only the glTF default `normalTexture.scale` of 1. That blocked authored assets which reduce normal detail through the standard normal-strength control. glTF applies the scalar to the decoded tangent X and Y components, then normalizes the vector before lighting. The renderer samples an 8-bit linear normal texture with trilinear filtering and normalizes the sampled tangent vector in the shader.

## Decision

Accept finite `normalTexture.scale` values in `[-1, 1]` for UV set 0. Bake the affine X/Y channel scale into a cooked linear RGBA8 texture during offline compilation. Keep Z and alpha unchanged. The runtime shader's existing post-filter normalization preserves the intended strength through bilinear and mip filtering, within the cooked 8-bit quantization error. A zero scale produces a flat tangent normal; a negative scale reverses tangent-space X/Y. Values outside this bounded range remain unsupported because their UNORM8 channels cannot be represented without adding a versioned runtime material parameter.

Cache cooked linear images by source image and effective normal scale. Each distinct cooked variant counts against the existing aggregate decoded linear-image budget. Unit-strength normal maps and metallic–roughness maps can continue sharing the unchanged decoded image. JSON, GLB and binary exports keep their existing pack versions because the normal strength is compiled into the image content.

## Consequences

- Common reduced normal strengths now pass through the same bounded compiler and material renderer path as unit-strength maps.
- The scale is quantized when encoded back to RGBA8; no runtime material ABI or renderer cost changes.
- This does not add normal-scale support above magnitude 1, other UV sets, tangents, arbitrary glTF materials, or production asset qualification.
- Specular image lighting remains experimental. The current arbitrary-HDR candidates still miss the frozen held-out smooth-metal quality gate, so this change does not enable them in the generic renderer.

## Validation

Compiler regressions cover half, zero and negative half strength; deterministic JSON/GLB output equality; binary pack round trips; and rejection beyond the bounded scale range. They assert the cooked normal channels directly. A Metal-backed synthetic material readback on the Apple M1 Max also verifies that a zero-strength variant changes more than 25 rendered pixels from the default-strength variant. This exercises the material path but is not authored-art review; representative close and grazing views remain a content acceptance gate.

## Reconsider when

The asset format carries a versioned normal-strength factor or higher precision normal data, and a representative asset route proves the benefit and cost of retaining that control at runtime.
