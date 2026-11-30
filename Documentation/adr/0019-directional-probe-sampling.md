# ADR 0019 — Directional probe sampling reference

The original roughness atlas loses directional specular response near grazing angles. The next offscreen reference instead evaluates the BRDF at the actual view direction and combines two importance distributions for the known synthetic HDR lobe. The existing prefiltered and 64-sample paths are evaluated against the same oracle. The new path is a benchmark control. The engine continues to use its analytic two-color lighting. [Multiple importance sampling, Veach and Guibas](https://graphics.stanford.edu/papers/combine/).

The environment has one known cosine-power lobe and a constant background. The background uses the existing 64×64 BRDF lookup. The directional contribution samples GGX half vectors and the normalized cosine-to-the-64th light distribution with equal counts. Each sample is divided by the sum of the two directional probability densities. The CPU prepares the sample directions once per material set and fixture. Metal evaluates the visibility and Fresnel terms and accumulates the result. The benchmark uses the same diffuse treatment as the earlier comparison.

The CPU trial reused the earlier 36-case oracle and added a separate group of off-lobe and grazing views. At 8 samples per distribution it missed two original directional cases and one holdout. Both 16 and 32 samples per distribution missed the original off-axis polished-metal grazing case. At 48 per distribution the CPU candidate cleared the original gate on both groups. Metal uses this last setting. Each direction buffer is 3,072 logical bytes, plus a shared 16 KiB BRDF lookup. Comparison images and the atlas still require their separate 64 KiB and 128 KiB per fixture. Color target, readback, driver and pipeline allocations are additional.

Run `swift run -c release aegis-benchmark --ibl-directional-report`. The optional `--evidence-dir EXISTING_DIR` saves the numerical manifest without overwriting. All three methods share the swatches, precision and view sequence. The report compares each RGB channel with the 131,072-sample CPU oracle under the original tolerance of 0.02 linear radiance or 5% of the reference, whichever is larger. It reports maximum absolute and relative errors independently. The 32,768-sample convergence control's largest component error was 0.000524.

| Method | Previous cases missed | Held-out cases missed | Held-out maximum absolute / relative error |
| --- | ---: | ---: | ---: |
| 64-sample image reference | 4/36 | 6/36 | 0.13001 / 59.4% |
| Prefiltered atlas | 13/36 | 9/36 | 0.14489 / 66.2% |
| Directional estimator | 0/36 | 0/36 | 0.00852 / 1.68% |

On the M1 Max, the one-pass matched workload used 8 warmups and 32 measured iterations per method with rotating order and serial completion. Each pass shades three full-screen swatches.

| Internal size | GPU reference p50 / p95 | Directional GPU p50 / p95 |
| --- | ---: | ---: |
| 1280×720 | 2.510 / 2.802 ms | 1.145 / 1.295 ms |
| 3840×2160 | 19.462 / 23.703 ms | 9.557 / 10.055 ms |

The synthetic quality gain is useful for comparison. The cost at 4K consumes more than half of the 16.7 ms reference frame budget before any other scene work. Further runtime work also needs support for arbitrary HDR images, varying normals, motion, and blends between environments. Preserve the estimator as a numerical reference and keep the next renderer work on a separate bottleneck.

## Image-driven proposal

Run `aegis-benchmark --ibl-image-sampling-report` for the CPU comparison.
It replaces the known analytic light distribution with a bounded
equirectangular image distribution. Each texel receives probability
proportional to linear luminance times its exact solid angle, mixed with
1/16 uniform solid-angle probability. A black image uses uniform probability.
The sampler draws uniformly in longitude and cosine of the polar angle
within the selected texel and uses a probability density per steradian.
The estimator splits the same total sample count between that proposal and
GGX half vectors. The control uses all samples for GGX. Texel lookup uses
piecewise-constant radiance in both cases.

The same specular integrand is independently integrated over every texel
by direct subcell quadrature. This checks the estimator and its sampling
measure. It shares the BRDF equation and does not check that equation
against another renderer. A constant image and a 48 × 24 image with three
asymmetric HDR patches exercise rotated normals, a pole-adjacent patch,
the longitude seam and a grazing view. The 16 × 16 versus 32 × 32 subcell
references differed by at most 0.000030 linear radiance. CI runs the input,
distribution and reference convergence checks without Metal.

| Total samples | GGX passing HDR cases | Mixed passing HDR cases |
| --- | ---: | ---: |
| 64 | 2/4 | 1/4 |
| 96 | 1/4 | 3/4 |
| 192 | 1/4 | 3/4 |
| 384 | 1/4 | 4/4 |

The per-channel threshold was 0.02 linear radiance or 5% of the reference,
whichever was larger. All constant cases passed. At 96 samples the mixed
proposal reduced the seam-grazing maximum absolute error from 0.02105 to
0.00088. It still missed the rotated smooth-metal case with a maximum
absolute error of 0.14448. This is evidence to keep the proposal benchmark-only
at practical budgets. The 48 × 24 CDF and row bounds use 9,416 logical bytes,
excluding source pixels and temporary weights. This CPU-only comparison
adds no GPU pass or runtime import path and gives no GPU timing or temporal
stability evidence. A practical candidate still has to handle concentrated
smooth reflections without increasing per-pixel sample counts to this range.
