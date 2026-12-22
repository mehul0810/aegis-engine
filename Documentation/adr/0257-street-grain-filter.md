# ADR 0257 — Filter undersampled street grain before lighting

## Decision

For #10, reuse the existing snapshot shader's procedural grain filter in
the street renderer. A filtered color texture alone leaves the procedural
signal underneath it point sampled. As a pixel covers half to one noise
cell along either axis, blend the signal toward its expected value of
0.985. This needs no history buffer and survives a camera reset.

The street camera writes an opt-in flag to the reserved Z component of
`textureFootprintScale`. Snapshot cameras keep their own policy. The
uniform layout and default street path stay unchanged. The shared shader
source changed, so rebuild offline snapshot libraries with the matching
builder and verify their digest before use. Keep older consumers paired
with their original resources.

## Acceptance

Run `swift run -c release aegis-benchmark --street-grain-check`. Walk forward
for twelve views at 60 Hz with directional shadows disabled and enabled.
At 320×180, compare road columns 72–103 and rows 130–156 with the mean
of each corresponding 4×4 block of unfiltered 1280×720 samples in linear
RGB. Exclude actors, stripes and silhouettes. Compare both mean absolute
color error and mean absolute error in consecutive frame differences.
Each baseline must exceed 0.001 and each filtered error must be below
half its baseline. The top eight sky rows must match exactly and resetting
the camera must reproduce the first filtered frame byte for byte.

This bounds one source of shimmer. Occlusion edges, skinned motion,
reconstruction quality, physical presentation and 4K performance still
require separate evidence.
