# Opt-in relief and volume comparisons

Run from the package root on a Mac with Metal.

    python3 Scripts/compile-metal-shaders.py
    AEGIS_TEST_RELIEF_VOLUME=1 swift test -j 2 --filter ReliefVolumeTests

Both compute passes use the existing serial grid limits of 4096 columns,
2048 rows and 1,048,576 total samples. The caller owns a retaining Metal
command on the setup queue, the input/output buffers, allocation accounting
and the choice of quality. Encode before enqueueing. Use disjoint, tracked,
device-local resources and preserve their contents until completion. Bind
a fresh output if earlier work still reads it. False means no output was
encoded. Do not display stale bytes. Keep the ordinary material or composite
when initialization, admission or GPU completion fails.

The Metal fixture fixes 128 × 32 samples, 20 completed commands per case,
nearest-rank p95 below 33.34 ms, no zero durations, at most 1 MiB for
allocated data buffers per fixture and absolute component error at most
0.0001. Allocation figures exclude command storage, pipeline state and
driver overhead. These checks measure offscreen command duration. They
provide no presented frame, independent game or general quality evidence.

## ReliefProfile (#163)

An extrusion repeats one cross section over all rows. Author nine heights
in 0…0.5 m with unit spacing. Use equal end heights on adjacent strips.
A local sample projects to x plus shear times height. Shear is bounded
to ±1, so segment projections stay monotonic. Provide the previous shear
for horizontal motion with fixed sampling origin and scale. The receiving
ground shadow projects along negative X at unit shear. Zero motion on
a miss has no history meaning.

Each output element is four floats. X gives the strip coordinate or
negative one on a miss. Y gives the local height slope, Z the binary
ground shadow and W the current minus previous displacement in metres.
Normal detail samples the flat footprint. Parallax takes one clamped UV
step. Both retain flat shadows and motion. Geometry intersects eight
piecewise-linear segments, owns the left edge and excludes the right edge.
Select detail in the caller using projected size and budget. The pass
does not schedule changes or modify collision or depth attachments.

The repeated four-segment ridge compares a close 0.125 m footprint per
pixel and a distant 0.5 m footprint. Compare every pixel against Double
bisection for the actual profile and analytic controls for both cheaper
paths. Require exact silhouette, shared seam coverage and shadow, including
256 and 64 expected silhouette differences from geometry on flat paths.
Reject invalid input and return to the identical normal-only result.
This orthographic strip does not establish arbitrary mesh displacement.

## BoxVolumePass (#164)

Use one axis-aligned homogeneous medium in a common local metre frame.
Camera and box corners are finite within ±65,536 m per axis. Extinction
and linear haze color come from SceneAtmosphere. Wetness and sky flags
have no effect. Each ray record contains three consecutive float4 values.

1. Unit world direction and nonnegative distance to the opaque hit.
2. Opaque linear RGB and nonnegative distance to one thin pane.
3. Straight pane RGB and opacity in 0…1.

The producer must supply finite records. The encoder validates buffer
capacity without reading GPU-owned contents. The pass integrates extinction
through the visible box interval, applies the same calculation to the
pane and composites the two results when the pane lies in front. Output
is opaque linear RGBA32 float data. Under pressure, disable extinction
while retaining compositing. Omit the whole pass to save dispatch cost.
There is no history or density grid to reset.

Test forward rays entering and leaving a box at Z 2…8 m, opaque depths
from 0 to 15.875 m and all 32 opacity steps behind and ahead of a pane at
4 m. Compare against the Double interval integral, reject invalid bounds
and aliasing, bypass fog at Z 3 m and reproduce the starting image exactly.
This excludes multiple glass layers, heterogeneous scattering and smoke.
