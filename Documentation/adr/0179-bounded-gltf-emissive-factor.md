# ADR 0179: bounded glTF emissive factor

**Status:** accepted for the experimental static mesh formats.

## Context

The bounded glTF importer previously discarded the core `emissiveFactor`, preventing authored screens, indicators and other self-luminous surfaces from retaining their material radiance. The current renderer has no global-illumination path that could use an emissive surface as a light source. Khronos defines the factor as a three-component linear multiplier, with each value in [0, 1] and a neutral default of zero.

## Decision

Store a finite linear RGB `emissiveFactor` on `SceneMesh.Material`, defaulting to zero and validating every channel in [0, 1]. The compiler reads only the core factor; `emissiveTexture`, `KHR_materials_emissive_strength` and other extensions remain unsupported. The opaque PBR shaders add this radiance to the lit material result before the existing distance haze. An emission-only material without metallic–roughness inputs uses a neutral dielectric default (metallic 0, roughness 1).

When any material has nonzero emission, the compiler emits JSON V7, sectioned `AEGISMSH` binary V4, and compact `AEGMSHBN` binary V3. With zero emission it preserves the prior JSON V6 and sectioned binary V3 outputs; the compact writer stays at V1/V2 when possible. Older formats remain readable.

This is a material radiance input. It does not light other objects, add bloom, or imply that tone mapping, exposure or indirect lighting is calibrated.

## Consequences

- Imported factors render through the generic snapshot and street material paths without adding texture objects or shader-pipeline variants.
- Emission is subject to the renderer's existing fog and HDR output clamps.
- Emissive formats grow their material record; zero-emission output keeps the previous reader version for pinned consumers.
- Emissive textures, emissive-strength extensions, occlusion maps, transparency, baked light transport and dynamic global illumination remain separate work.
- This synthetic support does not establish photorealistic authored-asset quality or a qualified production material system.

## Validation

Compiler checks cover deterministic JSON/GLB parity, neutral defaults, range rejection, and sectioned plus compact binary round trips. Apple Metal readbacks compare emissive and non-emissive materials in both snapshot and street renderers. These checks demonstrate the factor's GPU contribution on the tested machine, not representative art quality or indirect light transport.

## References

- [Khronos glTF 2.0 material schema](https://github.com/KhronosGroup/glTF/blob/main/specification/2.0/schema/material.schema.json#L417-L438)
- [Khronos glTF 2.0 material emissive factor](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html#material-emissivefactor)
