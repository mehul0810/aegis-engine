# ADR 0031 — Opt-in walking camera rejection diagnostics

The walking camera can hold a clear and visible eye when its preferred eye, swept step or bounded aim
fails. The existing outcome reports the hold and sampled visibility but cannot attribute it to a wall.

Carry the first failure out of the existing checks in solver order. The wall clipper returns the limiting
array index alongside the same distance; ties retain the first wall. Camera-only volumes return the first
intersecting index. There is no persistent authoring identity in the inputs. Record only when the caller
opts in, with a cap of 16 rejections and one final hold per solve. Do not retain a route history or write logs
from the engine. Expose the CPU result to offscreen and native consumers, independently of GPU completion.

Verify the reported wall and occluder index, visible held output, reset, and outcome parity with the trace
disabled. Compare offscreen Metal pixels for the same initial and held camera frames through the native host's
renderer factory. Persistent identity, a private gameplay trace and any changes to solver choice remain separate.
