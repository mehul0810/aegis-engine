# ADR 0181 — Opaque material variants

**Status:** accepted for static opaque materials.

## Context

Shader selection previously repeated the neutral material rule in two renderers.
Scalar changes must not create additional shader permutations.

## Decision

Author up to 16 validated `SceneMesh.Material` records per mesh and assign their
handles to contiguous submeshes. Use `StaticMeshPack.encodeBinary` and
`StaticMeshPack.decode` or the existing [glTF compiler](../development/static-mesh.md).
Derive `variantV1` from the cooked fields on load. Persisting an independently
editable key could contradict the texture bindings. No pack migration is needed.

| Raw value | Family | Inputs |
|---|---|---|
| 0 | legacy | Tint only |
| 1 | legacyTextured | Tint and sRGB base |
| 2 | metallicRoughness | Resolved factors |
| 3 | metallicRoughnessTextured | Resolved factors and sRGB base |
| 4 | mapped | Explicit factors and linear metallic-roughness or normal map |

Nonzero emission or coat without factors resolves to metallic 0 and roughness 1.
Absent maps in the mapped path use white base, unit factors and a disabled flat
normal. Reject mapped inputs without explicit factors, normal maps without mesh
tangents, invalid ranges and unsupported glTF bindings before GPU upload.
Use the existing source fallback for unavailable staged libraries. On malformed
data or setup failure, keep the previous renderer and retry with a valid pack.

## Consequences

Each snapshot renderer owns its mesh resources and shares pipelines across
handles for one fixed device, shader library and output format. A mesh with any
normal map selects tangent input for every submesh. The five families times two
vertex layouts bound creation to ten states. Material values remain uniforms.
`materialPipelineStatistics` counts setup requests and Metal creations only.
Street lighting and shadow permutations are outside this snapshot count.

Acceptance for #162 requires identical repeat binary cooks, rejection and retry
after truncation and invalid target format, ten creations for twelve requests
in each supported format, and zero differing bytes on the 128×128 neutral
fallback comparison with a visibly distinct metallic control. Run
`swift test --filter 'testCookedMaterialVariants|testNeutralMaterialFallback'`
on Metal. This is a functional budget. Driver memory, frame timing, custom
shader graphs and production game qualification are outside this evidence.
