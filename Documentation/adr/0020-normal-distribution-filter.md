# ADR 0020 — Discrete normal distribution filter

A normal mip usually averages its directions before evaluating the material. The earlier material diagnostic showed that this can create a bright specular highlight even when neither underlying normal produces it. The opt-in reference preserves the area covered by each authored direction and averages the separately evaluated radiance.

Passing `normalDistributionFiltering: true` to `StreetRenderer` selects the reference for one decoration with a valid tangent-space normal map and direct lighting. The map may contain up to four distinct RGB normal values. The existing validated image limit is 256×256, and alpha has no effect on normal identity. A fifth RGB direction, a missing map, a directional shadow, or an environment configuration rejects initialization before GPU resources are allocated. One direction follows the original shading path. The option defaults to off.

The uploader discovers the fixed palette, encodes each texel as one-hot linear RGBA coverage, and uses the existing area-weighted mip builder and trilinear sampler. Its RGBA8 texture replaces the original normal texture. The shader normalizes the sampled coverage to compensate for quantization and shades each nonzero orientation at the same tangent basis, base color, and metallic–roughness values. The path performs at most four direct-material evaluations. A 256×256 texture and all its mips occupy 349,524 logical bytes in either mode. The filter adds at most 64 logical bytes for the palette and a temporary CPU coverage image of at most 262,144 bytes during preparation. Driver overhead and the existing material resources are additional.

Use `swift run -c release aegis-benchmark --normal-distribution-report`. The optional `--evidence-dir EXISTING_DIR` retains the manifest and matched linear RGBA16Float sequences without overwriting. The quality check renders all pixels of eight 16×16 sequences. Each contains 25 matched camera positions, translating ±0.6 m and turning ±0.18 radians. The synthetic tangent, bitangent, flat, and held-out asymmetric three-direction maps run at roughness 0.2 and 0.75. The oracle separately shades each orientation at the exact same pose and combines its known coverage in linear light. Temporal residual RMS compares changes between consecutive images against changes in the oracle. It does not penalize correctly moving highlights.

Each channel must stay within 0.001 linear radiance or 2.5% of its oracle, whichever is larger. Both flat sequences matched exactly. Every varied-normal sequence passed the pixel, spatial, and temporal checks. On the asymmetric polished surface, spatial RMS went from 4.82628 to 0.000752 and temporal residual RMS went from 1.14571 to 0.000913. The same surface at 0.75 roughness went from 0.05878 to 0.0000470 spatial RMS and from 0.00427 to 0.0000642 temporal residual. The first experiment translated the camera without turning. Its rough-control temporal residuals were already small, and that run did not meet the relative temporal gate. The camera-turn test retains the same tolerances and changes the view direction enough to exercise moving highlights.

| Internal size | Existing GPU p50 / p95 | Four-direction filter GPU p50 / p95 |
| --- | ---: | ---: |
| 1280×720 | 0.251 / 0.401 ms | 0.644 / 0.659 ms |
| 3840×2160 | 0.482 / 0.626 ms | 1.490 / 1.965 ms |

All 200 disabled HDR frames matched a separately built renderer at the base revision byte for byte. The earlier minification report and all 43 saved default and shadow comparison images matched too.

The M1 Max timing uses the same panel, direct lighting, and constant UV which samples a mixture of all four orientations across the panel. It uses eight warmup pairs and 32 measured pairs with serial GPU completion. Costs are for this offscreen draw workload.

This reference targets discrete palettes. Ordinary continuous normal maps exceed its limit. Normal coverage is filtered separately from the color and roughness textures, so it does not model covariance between maps. Coverage quantization can also erase very small regions in deep mips. General normal-distribution filtering and its associated spatial and temporal tests remain open, including comparisons on continuous normals, production textures, and a representative native route.
