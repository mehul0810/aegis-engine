# ADR 0298: Render bounded UHD studies of an editable lab actor

## Context

The portrait editor is useful for shape comparisons but its small output
obscures eyelid, skin and hair defects. We need an explicit native reference
at 3840 × 2160 and a way to reject a cheaper sampling tier on the same
character. A feature query alone cannot tell us how the eyelashes survive
filtering, or whether an extra command queue saves time.

## Decision

Keep the current macOS floor, scene renderer, live viewer, and portrait
defaults. Add a landscape still option for a single detailed portrait.
Share the live ledger and immutable pack. Use a separate renderer so a
failed export leaves the session, pose and edited actor intact.

For measurements use a fixed 96-tick take. Use native sRGB as the control.
Only the optional spatial pass uses Metal 4, with a device-bound probe,
capability check, and explicit synchronization after the serial scene draw.
Preserve the existing linear HDR entry point. A forced request must fail
explicitly on unsupported hardware, denied optional admission or resolve
failure. Validate the project against the loaded asset. Stage the receipt
and five frames together with the existing exclusive cast writer.

For adaptive mode, warm both tiers and compare encoded RGB at ticks 0,
12, 19, 42 and 68. Require mean absolute channel error at most 4 overall
and 6 in the central third of both axes. Require the central 99th
percentile to be at most 40, with no newly all-white pixels. Store the
paired hashes and errors for inspection. Require lower p95 GPU and serial
times on the same 24 warmed ticks, spaced four apart. Incomplete timings
keep native. On an accepted comparison, use the existing adaptive
resolution hysteresis with a GPU budget of 85% of a 60 Hz frame and a
minimum three-quarter scale. Admission remains subject to live pressure.
The result is scoped to one invocation. It never updates a registry.

Keep the existing 512 MiB shared budget and limit optional target admission
to 96 MiB. Charge texture allocations and three raw frame equivalents for
staging. Hold charges through readback and retain the generation during
GPU completion, including after a timeout. Drop optional targets on denial.
On a failed adaptive resolve, repeat the same pose at native resolution.
Omit the incomplete GPU sample and retain the full serial elapsed time.

## Evidence boundary

The serial time includes the draw, GPU wait and any spatial resolve.
Exclude readback, PNG encoding, file writing and calibration. Report the
raw samples. A missing GPU sample prevents reporting a whole-take GPU
percentile. Ledger estimates, sampled process footprint and sampled device
allocation overlap. Report them separately. Framework-private work and
sampling gaps limit memory conclusions.

This is a still and diagnostic path. It does not qualify a Metal 4 scene
backend, a unified adaptive policy, display quality, live frame delivery,
human realism or a production hardware tier. See the
[lab guide](../development/character-lab.md) for the local entry points.
