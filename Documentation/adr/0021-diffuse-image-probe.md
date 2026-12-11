# ADR 0021: bounded diffuse image probe

**Status:** opt-in diffuse image lighting for the existing metallic–roughness renderer. This advances the diffuse part of REN-012. It does not resolve the rejected specular prefilter experiments or complete image-based lighting.

## Context

The current analytic sky cannot represent image detail. The evaluated split-sum probe missed directional and grazing-angle quality cases, while the directional importance-sampling reference passed its synthetic cases at a high per-fragment cost. A low-order diffuse probe provides a separate physically grounded image-lighting path while specular quality remains open.

## Decision

`StreetDiffuseEnvironmentProbe` accepts row-major linear RGB samples from an equirectangular image between 8×4 and 512×256 texels. Each channel must be finite and within 0…32 radiance. Construction integrates the real L2 spherical-harmonic basis with lat-long texel solid angles and applies the cosine-convolution factors. The result is nine RGB coefficients, 144 logical bytes, with no source image retained by the renderer. The public evaluator returns normalized diffuse radiance, E/π, for a world-space normal.

`StreetRenderer` accepts this value through `diffuseProbe:`. The path applies its diffuse response to PBR decorative meshes and the three existing opt-in instanced material groups. It composes with the fixed sun shadow and point light. The input map convention is +Y up, +X at longitude zero, and +Z for increasing longitude. The caller supplies already decoded linear radiance.

The probe path and the analytic two-color environment are mutually exclusive. It supports the selected mapped frontage as well as the PBR mesh and fixed instanced groups; normal-distribution filtering remains incompatible because that separate pipeline does not yet consume the diffuse input. Surface output contains diffuse probe lighting and direct lights. It does not contain probe-based specular reflection.

## Validation

`swift test --filter StreetDiffuseEnvironmentProbeTests` validates constant radiance, input rejection and several normals against an independent 65,536-direction sphere integral of a synthetic broad sky and directional lobe. The maximum per-channel tolerance is 0.035 linear radiance. The `aegis-benchmark --environment-check` path checks the mapped, textured and normal-mapped material pipelines, selected instanced groups, the HDR pixel equation, combination with a shadow, and rejection when the analytic and image probes are both supplied. The native-host frontage test additionally compares probe-enabled host/direct output and verifies changed pixels on a selected mapped building facade.

On an Apple M1 Max, the same offscreen street snapshot and mapped diffuse swatch were submitted in alternating on/off order after ten warmup pairs, with 120 measured pairs at each size. The PBR material and scene were identical. In the latest run, GPU p50/p95 was 0.077/0.094 ms without the probe and 0.093/0.112 ms with it at 1280×720, and 0.271/0.350 ms versus 0.384/0.393 ms at 3840×2160. CPU submission plus GPU wait p50/p95 was 0.317/0.384 ms versus 0.350/0.439 ms at 1280×720, and 0.526/1.185 ms versus 0.640/0.733 ms at 3840×2160. A preceding same-size run showed similar p50 changes, but tail ordering varies, so the harness does not support a precise tail-cost claim. The diffuse probe uniform is 144 bytes. These timings are a sparse synthetic street workload, not a full-screen shader comparison, interactive frame pacing, or proof of 4K at 60 FPS.

## Limits and review triggers

L2 truncation removes higher-frequency diffuse detail and may produce negative lobes, which the shader clamps to zero. The original probe consumes decoded RGB. [ADR 0051](0051-bounded-rgbe-diffuse-input.md) adds a bounded RGBE file path for the native lab. Probe residency, blending, parallax correction and specular lookup remain open. There is no evidence yet from a licensed production environment, a visible gameplay route or a sustained hardware capture. Revisit probe import and residency with the asset pipeline. Do not promote the rejected prefilter to the renderer until it passes the existing grazing and held-out directional gates. A later specular solution must also report same-workload memory, motion and GPU cost.

## Global crossfades

Use `interpolated(to:weight:)` to blend two validated probes in linear SH
space. Endpoints preserve their exact coefficients and out-of-range or
nonfinite weights are rejected. This agrees with blending two source
images before projection when their sampling coordinates match.

`StreetRenderer.updateDiffuseProbe` lets the owner change coefficients
for future encodes on a renderer initialized with the diffuse probe
pipelines. It does not rebuild pipelines or retain either source image.
The existing Metal uniform copy keeps already encoded work isolated.
A matched physical Metal test encoded two frames before submission,
updated the probe between them, and compared each frame byte for byte
to a separate constant-radiance control. This crossfade is global to the
renderer. Local probe selection, specular blending and native gameplay
timing are separate gates.

The same offscreen fixture checks the renderer initialized without probe
pipelines. It refuses the midpoint update and keeps byte-identical baseline
lighting. An empty-scene control verifies the fallback still draws the
mesh, and the probe-enabled renderer visibly responds to the same update.
The hosted test exercises an initialization choice on Metal. Device capability
selection and physical performance remain separate.
