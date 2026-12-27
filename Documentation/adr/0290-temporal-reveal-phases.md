# ADR 0290: Moving silhouette checks for each output position

## Decision

For [#10](https://github.com/mehul0810/aegis-engine/issues/10), keep
[the reverse comparison](0016-metalfx-offscreen-pilot.md#reverse-motion-counterexample)
as the combined check. A successful average can hide a failed column or a
bad peak. Offer a stricter measurement on the same scene and samples.

```sh
swift build -c release -j 2 --only-use-versions-from-resolved-file
bin="$(swift build -c release --show-bin-path)"
"$bin/aegis-benchmark" --mixed-metalfx-motion --stratified --trajectory -12 -45
```

The signed integer arguments are camera motion and slat travel in mm per
tick, respectively. Magnitudes are 1–20 and 1–60. The seven ticks, reversal
after tick four, jitter pattern and 640×360 to 1280×720 sizes are fixed.
Use 18 55 and −18 −55 for the other development paths. Run one path per
process. The command requires reactive MetalFX on macOS 14.4 or newer.
An unavailable device or failed input check gives no image verdict.
An admissible argument pair need not yield enough motion or valid samples.

Require 101–8,192 ordered distinct input reveals per measured tick. Keep
all four output positions, two across then two down. Use the same 2,384
large reference renders per tick for all five masks. Each mask needs its
own projected, deduplicated 256×144 wrong-footprint control. Reuse the
analytic check. Require the [original convergence and error bounds](0016-metalfx-offscreen-pilot.md#moving-edge-challenge)
for **each** position at each tick as well as the four combined scores.
Withhold quality when the footprint, grid progression or reflected layout
fails. Reject a candidate that exceeds a usable reference's limits. Missing
observations, withheld scores and rejections all prevent success.

To save the pixels, create a private directory and append
`--evidence-dir EXISTING_DIR`. The tool stages the data privately, then
links `moving-reveals.csv` directly into that directory. The destination
file must be absent. The filesystem must support hard links. An interrupted
measurement cannot expose a short CSV.
Completed measurements include failures. Check the exit status and the printed
controls as well as the file. Each row stores tick, input parameters, output
coordinates and linear RGB from the four grids, reflected grid, current
bilinear, reset, raw temporal and corrected results. Group by tick and
`2 * (output_y % 2) + output_x % 2`. The 32×32 grid is the comparison
target. The sparse CSV is capped at 64 MiB and retained reference grids
count against the 32 MiB logical transient limit.

For a repeat, preserve CSV order within each mask. Compute its 64-bit
FNV-1a fingerprint over the four little-endian bytes of each unsigned
`1280 * output_y + output_x` index, starting at `0xcbf29ce484222325`.
Print 16 lowercase hexadecimal digits. This checks sample selection.
Compare the file bytes separately. Read channel values as Float32.
RMS averages squared differences over all three channels and all
selected pixels before taking the square root. Peak is the largest
Euclidean RGB distance at any one selected pixel.

## Why the runtime filter stays unchanged

The combined reverse test can pass all four ticks even when individual
positions fail. On an Apple M1 Max running macOS 27.0.1, the original 2×
correction at `fcfb3599669099582e3850956a20adee42bedd28` produced the
following results. The comparison used the same input masks, controls
and reference samples. All numbers are offscreen release measurements.

| Camera, slats (mm) | Combined pass / reject / withheld | Individual pass / reject / withheld | Trial passes out of 16 |
| --- | --- | --- | --- |
| 18, 55 | 4 / 0 / 0 | 16 / 0 / 0 | 16 |
| −12, −45 | 4 / 0 / 0 | 11 / 5 / 0 | 16 |
| −18, −55 | 4 / 0 / 0 | 14 / 2 / 0 | 16 |
| 14, 49 | 4 / 0 / 0 | 13 / 2 / 1 | 10 |
| −19, −46 | 2 / 1 / 1 | 9 / 2 / 5 | 9 |

The trial adjusted per-axis sharpening, used motion along a boundary
to limit color transfer and reused coarse depth history to estimate
foreground coverage. Its development scores improved from 41 to 48
passing positions. The last two paths were reserved independently before
the trial and revealed after freezing the code, executable and scoring.
On 14, 49 it lost three previously passing positions despite keeping all
four combined passes. At tick 4 positions 1 and 3 and tick 5 position 2
it exceeded a reset-based bound. The negative path still had two rejected
and five withheld positions. The trial was rejected and is excluded from
the renderer. The five paths are now regression cases. Future candidates
need additional unseen paths.

The new command returns a nonzero status on both of the original reverse
paths on this machine. The previous pooled check still succeeds. Preserve
withheld results separately from rejected corrections when comparing
implementations. No evidence here establishes presentation, quality on a
second device tier, arbitrary geometry or a production rollout. Keep existing
native and spatial fallbacks available. See also the
[boarding reference](../development/interaction-lab.md#boarding-reveal-reference).
