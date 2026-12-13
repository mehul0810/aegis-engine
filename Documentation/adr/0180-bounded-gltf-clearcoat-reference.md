# ADR 0180 — Bounded glTF clearcoat reference

**Status:** accepted for the experimental static-mesh and rendering paths.

## Context

The imported opaque metallic–roughness material had no second specular layer. This prevented a vehicle consumer from authoring a clear-coated paint response using the existing bounded glTF-to-pack-to-renderer path. The Khronos `KHR_materials_clearcoat` extension defines a dielectric clear layer over the base metallic–roughness material. Its scalar factors are bounded to [0, 1], while amount, roughness and normal maps are optional inputs that would expand texture ownership, residency and filtering requirements.

The renderer has direct GGX lighting, a two-color sky approximation and a diffuse image-probe path. Its arbitrary-HDR specular candidates remain research and the project has no rights-cleared representative vehicle or pinned consumer capture for production qualification.

## Decision

Add `clearcoatFactor` and `clearcoatRoughnessFactor` as finite [0, 1] values on `SceneMesh.Material`, defaulting both to zero. The static glTF compiler accepts only these scalar fields inside `KHR_materials_clearcoat`, requires the extension in root `extensionsUsed`, and rejects clearcoat textures, extra extension inputs and all other extensions before a cooked pack reaches the renderer. Existing base-color factors and emissive factors remain linear RGB; base-color image pixels remain sRGB; metallic–roughness and normal-map pixels remain linear. No clearcoat texture allocation or pipeline permutation is added.

Use the interpolated mesh normal for the coat when no coat normal texture is authored; a base normal map changes only the base material. For each direct light, evaluate a dielectric GGX coat with F0 = 0.04. Apply the glTF layer weight once: attenuate the base by `1 - clearcoatFactor * viewFresnel`, and weight the coat lobe by `clearcoatFactor`. This keeps partial clearcoat linearly blended from the bare to fully coated result. Apply the coat after the existing water surface composition, and attenuate underlying emission by the same view Fresnel term. The two-color sky approximates coat reflection by blending reflected sky radiance toward its mean as roughness increases. The diffuse image-probe path attenuates its diffuse base response and retains direct-light coat highlights; it does not produce coat reflections from the diffuse probe. Coat roughness below 0.05 uses 0.05 in the single-sample reference to bound the lobe.

The importer selects JSON V8, sectioned `AEGISMSH` V5 and compact `AEGMSHBN` V4 only when either clearcoat scalar is nonzero. Earlier format versions and zero-clearcoat output remain unchanged. All readers validate the new fields before `SceneMesh` construction.

## Consequences

- An artist can preserve scalar clearcoat values through static glTF or GLB cooking, validated runtime packs and the existing Street and snapshot material renderers.
- The direct-light response uses another bounded GGX lobe without a texture or material-pipeline variant. The sky and diffuse-probe paths remain approximations; arbitrary-HDR clearcoat reflections are not implemented.
- Clearcoat map channels, `KHR_materials_clearcoat` variants outside the two scalar inputs, map residency and general material authoring/variant governance remain unsupported.
- Passing synthetic compiler, pack and pixel readbacks demonstrates implementation behavior only. It does not qualify vehicle paint, close/grazing response under moving highlights, temporal sparkle, outdoor/garage appearance, production upload cost, a pinned consumer, physical frame budgets or photorealistic art quality.
- Issue #97 remains open until its rights-cleared vehicle, approved comparisons, independent consumer, resource/timing measurements, physical M1 Max/base-M1 capture and review gates are proven.

## Validation

Validation on the implementation revision: `swift test --disable-sandbox`, `swift build --disable-sandbox -c release`, `python3 Scripts/compile-metal-shaders.py`, `python3 Scripts/test-snapshot-metallib.py`, the ABI 6 snapshot library build and digest verification, ADR validation/tests and capability validation/tests passed. The clearcoat pixel, layer-midpoint, base-normal isolation and back-facing-light regressions were skipped because this host has no Metal device. The GPU material reference command could not run for the same reason. A Metal-capable native consumer must still verify the pixels and source/bundled ABI 6 parity; visible quality on real art, physical cost and consumer qualification remain unverified.

## References

- [Khronos `KHR_materials_clearcoat` specification](https://github.com/KhronosGroup/glTF/blob/main/extensions/2.0/Khronos/KHR_materials_clearcoat/README.md)
- [Khronos glTF PBR overview](https://www.khronos.org/gltf/pbr/)
- [AEGIS issue #97](https://github.com/mehul0810/aegis-engine/issues/97)
- [AEGIS ADR 0018 — prefiltered probe evaluation](0018-prefiltered-probe-evaluation.md)
