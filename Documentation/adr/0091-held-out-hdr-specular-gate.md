# ADR 0091: held-out arbitrary-HDR specular gate

**Status:** frozen numerical gate for issue #7; benchmark-only. No runtime lighting path is adopted.

## Context

The arbitrary-HDR MIS reference currently covers medium and rough materials, but its material grid does not include the smooth-metal failure called out by issue #7. A held-out set must be fixed before comparing a new proposal so candidate tuning cannot change the inputs or acceptance rule.

## Frozen inputs and grid

Use two original, deterministic, linear-RGB 64×32 lat-long maps. Build rows north-to-south and columns left-to-right. Clamp every channel to `[0, 32]`; write no external image, asset, or game content.

- `heldout-sun-slit`: for each row let `t = y / 31`; initialize every texel to `(0.018, 0.024, 0.055) * (1-t) + (0.065, 0.048, 0.032) * t`. Then set the inclusive rectangle `(12...16, 13...19)` to `(1.5, 0.55, 0.18)`, `(45...46, 5...6)` to `(32, 24, 12)`, and `(7, 4...5)` to `(8, 20, 32)`.
- `heldout-gallery-panels`: initialize rows `y < 16` to `(0.025, 0.03, 0.05)` and remaining rows to `(0.04, 0.03, 0.025)`. Then set the inclusive rectangle `(8...11, 7...14)` to `(24, 14, 8)`, `(42...44, 18...23)` to `(3, 16, 28)`, and `(54...57, 5...8)` to `(30, 4, 1)`.

For each map, evaluate six fixed view cases with `N·V = [0.22, 0.38, 0.58, 0.78, 0.94, 0.47]`, azimuth `[-1.15, -0.55, 0.05, 0.55, 1.15, 2.10]` radians, and the last case using the normalized surface normal `(0.31, 0.22, 0.925)`; the other normals are `(0, 0, 1)`. Each case is fully metallic with roughness `[0.08, 0.12, 0.20, 0.35]`. This yields 48 fixed map/view/material cases.

All views use a negative local tangent sign. The surface frame is `T = normalize(cross((0,1,0), N))`, `B = cross(N,T)`, except that the unrotated normal uses the resulting equivalent local XY frame; world view direction is `T * Vx + B * Vy + N * Vz`. The report includes a SHA-256 digest over width and height followed by row-major RGB `Float64.bitPattern` values serialized little-endian. Frozen digests: `heldout-sun-slit` = `e7f5c34c073dd8a2ed83eb7a5ec249d1cf6c36bd1893f03c8fadcf8a2dbce8d1`; `heldout-gallery-panels` = `7457c47bab9f2f1f303793fcd01700f596be05b13b7e932ada0f81798b944239`.

## Frozen reference and candidate measures

Reference the outgoing-hemisphere Cook–Torrance GGX integral with `alpha = roughness²`, `D = alpha² / (π * (N·H² * (alpha² - 1) + 1)²)`, Schlick Fresnel, and separable Smith visibility: `G = 4 * N·L * N·V / ((N·L + sqrt(alpha² + (1-alpha²)*(N·L)²)) * (N·V + sqrt(alpha² + (1-alpha²)*(N·V)²)))`. Use bilinear lat-long radiance lookup and midpoint quadrature tiers `512×1024`, `1024×2048`, and `2048×4096` (polar × azimuth); report both successive deltas and require the final two tiers to agree in every channel within `max(0.005, 1% of the finer value)`. If the final tier does not converge, the case is unresolved and cannot count as a pass.

Compare the existing NDF-GGX plus environment-alias balanced MIS estimator with one bounded view-aware candidate, visible-normal (VNDF) GGX plus the same environment-alias proposal and balance heuristic. For both, fix the per-proposal sample grid at `[32, 64, 128, 256, 512, 1024]` and eight deterministic sequence shifts through 1024. The GGX proposals share Cranley–Patterson shifted radical-inverse inputs in bases 2 and 3 (streams 31 and 37); the environment proposal uses bases 5, 7, and 11 (streams 13, 17, and 23). This shifts both proposals for both candidates. Report mean and maximum per-case maximum-channel absolute error, maximum per-case relative error (denominator floor `1e-5`), misses, and shifted-sequence misses. A case passes only when every channel satisfies `abs(candidate-reference) <= max(0.01, 0.03 * abs(reference))`.

The 48 cases, both HDR maps, oracle equation, quadrature/refinement rule, sample counts, sequence shifts, and tolerance above are frozen before candidate implementation. Candidate results are evidence, not runtime acceptance. The optional Metal probe repeats each held-out query over 320×180 outputs at 64 and 512 samples per proposal; it uploads CPU-precomputed directions and environment PDFs, then measures the compute evaluation and bilinear texture fetch. It excludes GPU proposal construction, alias-table preparation, PDF calculation for generated samples, upload, scene integration, temporal work, and display cost. Its GPU time is a bounded compute-path measurement, not a full IBL frame budget. Visual transitions, renderer integration, and authored HDR validation remain separate gates.

## Results on the frozen gate

The independent Double oracle converged on all 48 cases. Both candidates were evaluated with the same shifted GGX sequence dimensions and alias environment proposal. Miss counts below aggregate all eight deterministic shifts (384 results per candidate/sample count); each error statistic summarizes the first deterministic shift in each of the 48 cases:

| Candidate | Samples/proposal | Misses / 384 | First-shift mean max-channel absolute error | First-shift maximum absolute error | First-shift maximum relative error |
| --- | ---: | ---: | ---: | ---: | ---: |
| NDF-GGX MIS | 512 | 23 | 0.00899 | 0.20507 | 16.10% |
| Visible-normal GGX MIS | 512 | 15 | 0.00599 | 0.16294 | 19.72% |
| NDF-GGX MIS | 1,024 | 15 | 0.00430 | 0.04837 | 15.81% |
| Visible-normal GGX MIS | 1,024 | 9 | 0.00389 | 0.03843 | 8.19% |

Neither candidate meets the numerical gate at 1,024 samples per proposal. On an Apple M1 Max, the seven-run 320×180 Metal evaluation at 512 samples per proposal had median timings of 4.28 ms for NDF MIS and 4.28 ms for visible-normal MIS on `heldout-sun-slit`, and 4.25 and 4.25 ms respectively on `heldout-gallery-panels`. The maximum GPU-versus-Double-CPU candidate difference was `6.39e-5` absolute and `0.030%` relative. The shader evaluated precomputed sample directions and environment PDFs, so it does not measure GPU proposal generation or full renderer workload. The [reference figure](../development/heldout-hdr-specular-reference.svg) shows tone-mapped synthetic inputs and per-case sequence misses.

### Follow-up candidate screen (2026-12-13)

The frozen inputs, oracle, tolerance, counts, and eight shifts above did not change. Additional benchmark-only proposals were screened before considering renderer integration:

| Candidate | 512 samples/proposal | 1,024 samples/proposal | Preparation and profile scope |
| --- | ---: | ---: | --- |
| MIS-compensated luminance (`cI=0.5`) | 20/384 misses | 10/384 misses | 0.223–0.563 ms alias-table preparation across two runs; uniform-environment fallback passed. |
| Per-case HDR × Cook–Torrance product proxy, balanced MIS | 16/384 misses | 9/384 misses | 10.174–20.092 ms to prepare 48 view/material tables across three runs. On Apple M1 Max, precomputed-query Metal medians at 512 were 4.266/4.396 ms for the two maps, versus 4.282/4.240 ms for the visible-normal baseline. |
| Product proxy with generalized power MIS (`beta=1.5`) | 17/384 misses | 10/384 misses | 10.209–21.389 ms table preparation across two runs; CPU-only quality comparison. |
| Nested Owen-scrambled low-discrepancy sequences with the baseline environment PDF | 17/384 misses | 6/384 misses | 0.187–0.546 ms sampler preparation across three runs; CPU-only quality comparison. |

Every alternative in this table misses the zero-miss numerical gate at 1,024 samples per proposal. The remaining baseline and product-proxy misses are on the roughness `0.35` cases; the Owen candidate improves the aggregate count but has not been checked in a representative renderer workload. Product-proxy Metal timings reuse CPU-precomputed directions and PDFs and exclude proposal generation, table construction, uploads, scene passes, temporal work, and display cost. These are diagnostic measurements, not runtime IBL budgets. The experiments do not authorize replacing or enabling a production path. The product-proposal method is informed by [Fast Product Importance Sampling of Environment Maps (SIGGRAPH 2018)](https://history.siggraph.org/wp-content/uploads/2022/09/2018-Talks-Estevez_Fast-Product-Importance-Sampling-of-Environment-Maps.pdf); the normal-independent compensation screen is informed by [MIS Compensation (TOG 2019)](https://cgg.mff.cuni.cz/~jaroslav/papers/2019-mis-compensation/2019-karlik-mis-compensation-paper.pdf).

### Owen Metal evaluation

Run `python3 Scripts/test-ibl-hdr-heldout.py --owen .build/out/Products/Release/aegis-benchmark`
after a release build (adjust the build directory for SwiftPM). Apple M1 Max on
macOS 27.0.1 measured sun-slit / gallery medians of 0.9054 / 0.5419 ms at 64
and 4.4220 / 4.2610 ms at 512 samples per proposal. The maximum absolute
difference against the same CPU estimator was 0.000089 across these profiles.
Directions and PDFs for both proposals use the CPU Owen sequence. The GPU
evaluates the same bounded kernel as the baseline. Agreement between these
implementations does not resolve the six independent oracle misses at 1,024.

### Filtered product sampling

[ADR 0287](0287-bilinear-specular-sampling.md) retains the same matrix, independent
quadrature and thresholds. It records the later zero-miss result and the separate
cost of generating, uploading and evaluating its queries on Metal.

## Consequences

The held-out gate can show whether view-aware sampling improves smooth-metal accuracy at a fixed work budget. Even a numerical pass cannot authorize integration until a corresponding Metal path has matched output, a physical GPU cost measurement in a representative workload, and native visual review. Runtime fallback and lighting ownership remain unchanged.
