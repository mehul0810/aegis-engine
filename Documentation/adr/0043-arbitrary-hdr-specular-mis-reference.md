# ADR 0043: arbitrary-HDR specular MIS reference

**Status:** benchmark-only research; no runtime lighting path is adopted.

## Context

The analytic-probe MIS experiment passed synthetic quality checks but could not importance-sample arbitrary HDR texels. The split-sum atlas remained inaccurate at grazing angles. A bounded arbitrary-HDR candidate needs comparison against an integration method that does not use either proposal sampler.

## Decision

Add the CPU-only `aegis-benchmark --ibl-hdr-importance-report` reference. It constructs two 64×32 procedural HDR maps with a horizon, building silhouettes, windows, and area emitters, plus a uniform-radiance calibration map. No external or game-owned image is read.

For each map, a 16-byte-per-texel Walker alias entry stores the branch threshold, alternate index, and both texel probabilities. Probabilities use linear luminance with a 1% mean-luminance floor, multiplied by exact latitude-longitude texel solid angle. The candidate combines equal sample counts from the GGX half-vector distribution and the texel distribution using the balance heuristic. The environment proposal uses Cranley–Patterson shifted Halton coordinates in bases 5, 7, and 11; eight deterministic shifts are evaluated for each of the 96 map, view, and material cases at counts up to 1,024 samples per proposal. The cases cover six moving-camera azimuths, two rotated normals, and four dielectric/metallic roughness combinations.

The independent outgoing-hemisphere midpoint integral uses 64×128 and 128×256 polar/azimuth grids. All 96 cases converged at the 128×256 tier. At 1,024 samples per proposal, all 96 cases passed the 0.02 linear or 5% per-channel quality tolerance across all eight shifts (0/768 misses). At 512 samples, three of 768 sequences missed; at 256 samples, seven missed; at 64 samples, 63 missed. A single sequence per case at 16,384 samples also passed all 96 cases. At 65,536 samples, that sequence's maximum absolute error was 0.00136 and maximum relative error was 0.32%.

The three RGBA16Float source maps use 49,152 logical bytes together; their alias tables use 98,304 bytes together. The table PMFs normalized within floating-point tolerance, reconstructed with maximum error below 5×10⁻¹⁰, and returned PDFs consistent with texel lookup. These are bounded CPU reference measurements, not GPU storage or timing evidence.

## Alternatives

- **Integrate this sampler into the renderer:** deferred because the quality-gated 1,024 samples from each proposal have no measured GPU cost and are not a demonstrated real-time budget.
- **Restore the failed split-sum atlas:** rejected because it still misses directional and grazing-angle quality cases.
- **Use the analytic-lobe estimator for arbitrary maps:** rejected because it depends on known analytic lobes and does not cover arbitrary texel distributions.
- **Adopt a prefiltered view-aware texture now:** deferred until its angular representation, memory footprint, bake cost, and oracle accuracy are measured.

## Consequences

- The production-quality workstream now has a reproducible arbitrary-HDR quality reference and a CI regression.
- The current estimator establishes quality on these synthetic maps and eight fixed sequence shifts only. It does not validate authored panoramas, temporal stability during a continuous camera path, multiple blended probes, material filtering, or a native display.
- The sample count required for quality is not a runtime budget. A lower-cost estimator or prefilter must pass the oracle before engine integration.
- GPU headroom, combined-scene performance, texture residency, and visible native behavior remain unverified.

## Validation

Run `swift build -c release` followed by `python3 Scripts/test-ibl-hdr-importance.py /path/to/aegis-benchmark`. The regression checks fixture bounds, alias PMF reconstruction, sample/PDF agreement, independent-oracle convergence, full 96-case coverage, and the 1,024-sample quality gate across eight deterministic shifts. It does not create a Metal device or claim GPU performance.

## Reconsider when

Reduce the sample count toward a plausible per-pixel runtime budget or evaluate a view-aware prefilter, verify the result on broader HDR maps and continuous camera paths, then measure shader cost in a combined scene on Apple Silicon before considering runtime use.
