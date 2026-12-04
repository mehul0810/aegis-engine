# ADR 0135 — Versioned scene-snapshot material mip policy

## Problem

`SceneSnapshotRenderer` previously gave an albedo texture a full mip chain only when a normal or metallic–roughness map was also present. Its albedo-only shaders used linear texel filtering without mip selection. A material therefore changed distance filtering when an author added a secondary map, and its logical resource charge changed with that unrelated choice.

## Decision

Define internal policy version 1 for generic scene-snapshot material textures. Every authored RGBA8 material image uses a complete floor-halved chain through 1×1. The same policy supplies mip dimensions to `MaterialMipChain`, logical RGBA8 byte accounting, and the sampler descriptor used by snapshot fragment functions. Sampling uses normalized UVs, clamp-to-edge, linear minification and magnification, and linear interpolation between mip levels.

Keep existing channel semantics: base color remains sRGB RGBA8 and its RGB values are averaged in linear light; alpha and linear material maps are averaged as linear values. Missing-map fallbacks retain their existing white base-color, white metallic–roughness, and flat-normal values and their single 1×1 allocation.

The version is explicit in `SceneSnapshotMaterialTexturePolicyV1`. A future change to level dimensions, reduction, color-space handling, or sampler behavior must introduce a reviewed policy version rather than silently changing this contract.

## Alternatives considered

- Keep mip generation conditional on mapped materials. This preserves lower albedo-only memory use but keeps visible filtering dependent on unrelated map presence.
- Let Metal generate mip levels. This does not provide the existing explicit sRGB and odd-dimension reduction rule shared with CPU accounting.
- Change the older street renderer in the same increment. The reported issue and acceptance path concern the generic snapshot renderer; the separate street renderer remains outside this bounded policy change.

## Consequences

- A 128×128 RGBA8 image accounts for 87,380 logical bytes across its full chain instead of 65,536 base-level bytes. The same dimension helper drives CPU generation and admission, including odd dimensions and the final 1×1 level.
- Snapshot albedo-only, scalar-textured, and mapped pipelines use the same sampler state. Snapshot-specific fragment entry points take that state explicitly; legacy street fragment entry points keep their existing static samplers.
- The offline snapshot shader-library manifest advances from shader ABI 1 to ABI 2 because the selected snapshot fragment entry points now require a bound sampler. The manifest schema remains version 1; the artifact builder's source digest and selected-symbol list track the new interface.
- The change adds bounded startup CPU work and resident texture bytes to albedo-only snapshot materials. It does not add compression, anisotropic filtering, streaming, or a physical residency claim.

## Validation

The V1 chain, byte-count and sampler-descriptor unit tests passed. `swift test -q` and `swift build -c release` passed. Renderer admission tests cover albedo-only, scalar-textured, metallic–roughness-mapped, and normal-mapped inputs, including the full chain, mapped fallback pixels, normal-map tangents, and a one-byte-under rejection.

On Apple M1 Max, the deterministic 128×128 black/white checker readback passed for all four material paths. At distance, each checker matched the sRGB 188 gray reference within a two-byte mean RGB tolerance; close views differed from the gray reference by more than eight bytes, and the far → close → far sequence repeated. A neutral metallic–roughness map matched scalar-textured albedo within a one-byte mean RGB tolerance. This validates the synthetic fixture and renderer binding behavior, not authored material quality.

All five Metal shader sources compiled. The six snapshot metallib tests passed, a rebuilt ABI 2 artifact verified offline, and the optional device probe loaded all nine selected functions on Apple M1 Max. The existing 1280×720 scene-snapshot benchmark also passed at 64, 256, and 1,024 synthetic instances; it uses untextured meshes, so it is not a mip performance measurement. Native presentation of textured material content, other Apple GPU families, 4K behavior, and sustained mip-generation/upload cost remain unverified.
