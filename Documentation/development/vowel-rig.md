# Diagnostic vowel playback and facial articulation

Run the offscreen control on a unified-memory Metal device.

    AEGIS_TEST_VOWEL_RIG=1 swift test -j 2 --filter VowelRigTests

The test authors its own mesh, audio and curves. It uses the same four
anchor definitions as DialoguePlaybackTests and the public
FacialPerformance, FacialShapeVertex and DialoguePlayback APIs. See
[playback ownership](playback-and-weather.md) for the caller's clock and
save obligations. This control exercises visual vowel targets and an
articulation fade on a flat measurement rig. It does not measure natural
speech, face likeness, mesh simplification, speakers or display latency.

## Frozen checks

Render 96,000 mono PCM frames at 48 kHz entirely offline. The source
combines a 120 Hz fundamental and two synthetic harmonic pairs. The open
vowel uses 720 and 1,200 Hz. The rounded vowel uses 480 and 840 Hz.
Sample the rendered frame cursor once per 400 frames. Require exact tick
alignment, including the start and end of the two-second take. At ticks
60, 120 and 180 check the preceding block by projection onto the two
lower formants. The matching amplitude must exceed 0.11 and the competing
amplitude must stay below 0.01. These are selected landmarks, not a
recognition or latency estimator.

The caller builds seven rectangles from displaced anchors at one pixel
per millimetre and renders them into a 128 × 128 Metal RGBA8 target.
Jaw opening changes the height of the lip gap. Rounding narrows it.
Smile moves the mouth corners. Eyelids and brows have distinct raster
tags. Fade articulation using a cubic transition from full at tick 60
to one quarter at tick 120 and back to full at tick 180. Read back each
frame. Require the open aperture to measure 32 × 23 pixels and the
reduced rounded aperture 26 × 3. Neither dimension may change by more
than two pixels per step. At interruption hold the playback cursor,
reject an invalid strength and compare the full-detail 12 × 3 aperture
with unchanged expression pixels. Resume with exact pixel equality.
The end image must match neutral.

The fixture retains a single Metal target capped at 1 MiB. It waits for
each submitted command before readback and reuse. Over 241 timeline
draws plus two interruption controls require p95 below 5 ms for sampling,
geometry assembly and CPU submission, and below 33.34 ms for the GPU
command. The CPU interval excludes audio synthesis, audio rendering,
waiting, readback and comparison. These budgets apply only to the fixture.
