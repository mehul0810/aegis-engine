# ADR 0287: Sample filtered HDR radiance with a view-dependent guide

## Decision

For [#7](https://github.com/mehul0810/aegis-engine/issues/7), measure an opt-in
lighting candidate in `aegis-benchmark`. Keep the default renderer and all
[previous comparisons](0091-held-out-hdr-specular-gate.md) available.
A separate scene experiment must establish the cost of using the result,
interpolation accuracy, continuity and fallback.

A bright texel also lights directions inside its neighbors. Draw its center
from a cumulative table of the existing luminance and GGX product weights.
Add independent triangular offsets of up to one texel along each dimension.
Wrap longitude and mirror offsets at the two poles to match clamped
bilinear sampling. Evaluate the resulting bilinear density at **both**
sets of samples. Divide by the latitude-dependent solid angle per texel
and use balanced multiple importance sampling with GGX visible normals.
The guide affects sampling only. The integral still uses the original map.

[Density controls](../../Benchmarks/GPU/SpecularTentControls.swift) cover
texel centers, zero-mass plateaus, the probability boundary, wrap, both
polar caps and a unit integral to 1e-8. A black map exercises the existing
near-empty product fallback. The sample and reloaded densities must agree
to 1e-5. Reject invalid inputs before evaluating the candidate.

## Reproduction

From the repository root on a Mac with Metal, use Python 3.11 and a release build.

```sh
swift build -c release -j 2 --product aegis-benchmark
bench=.build/release/aegis-benchmark
for mode in --tent --tent-moving --tent-seam
do
    python3 Scripts/test-ibl-hdr-heldout.py "$mode" "$bench" || exit 1
done
out=$(mktemp -d)
for grid in heldout moving seam
do
    "$bench" "--ibl-hdr-$grid-tent-report" > "$out/$grid.json" || exit 1
done
python3 Scripts/render-ibl-hdr-heldout-reference.py "$out/heldout.json" "$out/reference.svg" \
    --tent "$out/moving.json" "$out/seam.json"
```

The [checker](../../Scripts/test-ibl-hdr-heldout.py) fixes the six 64×32 RGB
input hashes, normals and view directions independently of the report.
All three matrices retain ADR 0091's three-tier hemisphere quadrature,
roughnesses, metallic surface with base RGB (0.8, 0.5, 0.2), sample counts
and eight shifts. Require convergence of the last two tiers within the
larger of 0.005 and 1% per channel. Compare each shift to the finest tier
within the larger of 0.01 and 3%. Require zero misses at 1,024 samples
**per proposal** (2,048 radiance lookups per query). Metal must also match
the CPU estimator within both 0.01 absolute and 3% relative error.

## Results on 27 December 2026

The original Owen comparison still missed 6/384 at 1,024. A
view-independent tent experiment passed the original set but missed
3/512 on the moving views. The product guide below was selected before
testing the separately authored copper and glass maps. Those include a
split highlight at the longitude seam, polar light and tilted frames.
Future changes should treat all six maps as regression cases.

| Matrix | Shifts tested per count | CPU misses at 32 / 64 / 128 / 256 / 512 / 1024 | Metal misses at 1024 |
| --- | ---: | --- | ---: |
| ADR 0091 | 384 | 35 / 12 / 0 / 0 / 0 / 0 | 0 |
| Moving views | 512 | 53 / 13 / 1 / 0 / 0 / 0 | 0 |
| Seam and poles | 384 | 85 / 19 / 2 / 0 / 0 / 0 | 0 |

All 160 references converged. The [paired swatches](../development/specular-tent-reference.svg)
show the finest integral and the worst Metal shift under the same display
mapping. Comparisons use linear RGB before mapping.

Apple M1 Max, 32 GB, macOS 27.0.1 (26A434), Swift 6.4 release.
All times are milliseconds. Dense columns cover one warmup and seven
timed 320×180 evaluations of **repeated** 24 or 32 queries at shift zero.
Sparse covers one result per distinct query for each of the eight shifts
at 1,024. Peak error is the fraction of the per-channel oracle limit used
by the worst sparse sample. The remaining maxima cover all profiled counts.

| Map | Peak error | Dense median 64 / 512 / 1024 | Max dense | Max sparse | Max submit | Cold bound | Max directions | Max input upload | Workspace bytes |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| heldout-sun-slit | 4.91% | 0.9231 / 4.4216 / 8.8128 | 8.8292 | 1.8005 | 0.0243 | 104.206 | 13.561 | 0.096 | 6917888 |
| heldout-gallery-panels | 24.63% | 0.9168 / 4.4155 / 8.8117 | 8.8226 | 1.8492 | 0.0236 | 99.865 | 9.267 | 0.096 | 6917888 |
| city-dusk | 17.84% | 0.9239 / 4.2821 / 8.8158 | 8.8378 | 1.9232 | 0.0166 | 92.269 | 12.485 | 0.112 | 8229888 |
| gallery-panels | 21.78% | 0.9225 / 4.4173 / 8.5548 | 8.8403 | 2.2802 | 0.0123 | 92.143 | 12.383 | 0.116 | 8229888 |
| copper-arcade | 17.19% | 0.9494 / 4.4151 / 8.5396 | 8.8327 | 1.7286 | 0.0200 | 78.675 | 9.348 | 0.099 | 6917888 |
| glass-canopy | 17.05% | 0.7353 / 4.4185 / 8.5455 | 8.8227 | 1.3982 | 0.0137 | 78.641 | 9.353 | 0.094 | 6917888 |

Nearest-rank p95 is the maximum for these seven- and eight-command sets.
Require GPU <33.34 ms and CPU submission <5 ms separately. The 500 ms cold
limit includes pipeline setup, fixture creation and upload, table creation,
density checks and the slowest paired direction preparation and input upload.
It conservatively charges both maps' shared preparation to each. Directions
and PDFs come from the CPU. The submission number excludes that work and
the wait for completion. Reusing inputs is valid only for identical queries.

The workspace allowance of 32 MiB includes the tables, two dispatch
allocations and CPU inputs plus conversion space. The largest process
high-water mark across the three runs was 28,295,168 bytes measured with
`/usr/bin/time -l`, below 512 MiB. The report samples RSS before encoding.
Keep those counters separate. No timings here include scene integration,
full-screen unique queries, native presentation or display refresh.

[ADR 0288](0288-planar-specular-response.md) uses the same sampler to
precompute a small view-dependent response. It measures scene costs
separately and compares paired images at three fixed cameras.
