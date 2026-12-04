# ADR 0083: Queued HDR lighting lookup

## Decision

Expose a bounded AegisMetal pass that updates one tracked RGBA16Float
texture from a trusted consumer kernel. The declared dimensions fit both
an engine cap and the caller's logical allocation budget. Accept only a
kernel from the queue's device and retain one pipeline and texture.

The consumer supplies finite packed parameters, reads the lookup later
in the same retaining command, and commits commands in the intended order
to the same queue. The pass can encode consecutive commands before
waiting for any to complete. It has no cross-queue synchronization and
owns no history or environment model. Consumers define their directional
mapping, sky or other analytic lighting and filtering.

## Evidence

The Metal fixture fills and reads a non-aligned grid from two queued
commands using different parameters and the same texture. It checks
allocation bounds, invalid kernels and parameters, and command ownership.
Logical bytes exclude allocation alignment and driver overhead.
