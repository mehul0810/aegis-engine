# ADR 0208: Share a bounded scene traversal and keep motion and detail independent

Keep the default renderer and macOS 14 deployment floor. A consumer can
exercise each of these paths separately before considering a combined run.

* Supply StaticDrawCullingPass with a full world box and a triangle-aligned
  coarse prefix of the same draw. Only discard optional detail when the
  nearest point on the box exceeds the chosen distance. Keep the original
  draw available for recovery. The consumer owns mesh partitioning and
  must preserve coverage, material boundaries and winding.
* Supply HDRTemporalUpscalePass with matching current and previous models
  for opaque rigid draws. Reproject against scene depth after camera motion.
  Match the rendered vertices and jitter convention. On cuts, discontinuity,
  or a lost predecessor, reset both histories. Animated vertices, transparent
  surfaces and offscreen motion require separate handling.
* On supported macOS 26 devices, adapt an existing traversal with
  SceneDrawEncoder. SerialMetal4ScenePass clears and stores depth or HDR
  color with depth, retains declared resources through feedback and uses
  bounded constant storage. Bind all resources needed by each pipeline.
  Complete producers before entry and do not reuse submitted storage after
  timeout until completion. Discard a retired pass and recover on fresh
  targets. Keep an ordinary Metal path for unsupported configurations.

This deliberately synchronizes queues to isolate correctness. Final-command
timestamps omit earlier passes. Use elapsed time across encoding and
completion for serial comparisons and keep this path out of automatic
resolution control pending whole-frame measurements and rollout review.
