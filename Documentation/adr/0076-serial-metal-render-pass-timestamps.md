# ADR 0076: Measure render stages on a single serial Metal command

## Context

A whole-command timing can reveal a regression without identifying whether the shadow pass, scene shading, or output resolve is driving it. Splitting an existing frame into separate command buffers would change its submission behavior.

## Decision

Provide an opt-in `AegisMetal.SerialRenderPassProfiler` for offscreen consumers. Attach a bounded sample buffer to each existing render pass in command order. Record vertex and fragment start and end timestamps at Metal stage boundaries. Resolve up to sixteen passes after the retaining command has completed and reuse the buffer for the next serial command. If encoding aborts before submission, discard that capture and allocate a new sample buffer so old descriptors cannot write into samples for the next command. Convert GPU deltas using the device's CPU and GPU clock pair before and after submission. Discard samples outside that command's clock window, including zero, error, or decreasing values. Unsupported devices report an explicit diagnostic.

Keep normal encoding on its existing path. The tone map pass can attach the sampler when opted in. The profiler does not allocate game textures, change pixels, or track work across multiple commands. Counter sampling can perturb timing. Stage windows can overlap and their percentiles cannot be added. Compare an uninstrumented command distribution separately using the same scene.

## Scheduled opaque pass

The `SceneSnapshotRenderer.encodeScheduled` overload with `profiler:` creates
its own fresh pass descriptor and uses the frame's existing command.
The caller keeps the profiler on one serial lane, submits the frame and
reads counters only after the command completes. This overload requires an
idle profiler even when it has capacity for more than one pass. A refused
attachment preserves an unread prior capture. Failure after attachment invalidates
that command's timing set. Abandon the frame on encoding failure. If the
caller cancels after successful encoding, discard the unsubmitted capture.
Retire the profiler if its replacement buffer allocation fails. Leave
other rendering paths unchanged.

The [paired diagnostic](../../TESTING.md) measures only the scheduled
opaque pass, separately from its normal command series. Use
`aegis-benchmark --scene-environment-check --stage-timings` for the raw
control. The paired script verifies each instrumented readback against
the image of the same input without counters, checks all samples and
requires the target ledger to drain.

## Validation

A Metal test measures the HDR resolve, verifies that an extra pass and an early read are rejected, then reuses the buffer for the next command. It also checks that a discarded command's buffer is replaced. On the reference M1 Max, three CPU-clock spans from `sampleTimestamps()` agreed with elapsed monotonic time scaled to nanoseconds within 4 microseconds over approximately 55 milliseconds. Use a representative consumer for actual pass costs and record any unavailable stages as missing samples.

See the Apple documentation for [stage boundary sampling](https://developer.apple.com/documentation/metal/sampling-gpu-data-into-counter-sample-buffers) and [timestamp conversion](https://developer.apple.com/documentation/metal/converting-gpu-timestamps-into-cpu-time).
