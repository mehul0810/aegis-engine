# ADR 0207: Isolate serial reconstruction and static indirect draws

Keep the existing renderer by default. These three experiments have separate
admission checks and can be evaluated independently.

* StaticDrawCullingPass writes one nonindexed indirect argument per validated
  world-space box on the same tracked command as its subsequent draws. Supply
  the matching vertex buffer, pass matrix and byte offset using the supplied
  stride. Keep animated and displaced geometry on the direct path. If the
  pass is unavailable, fall back to CPU bounds or direct draws. This saves
  rejected vertex work but still submits each draw and binds each material.
* SerialMetal4SpatialPass takes a completed linear HDR texture. On macOS 26
  or newer it uses an independent Metal 4 queue with explicit residency.
  Resolve only one frame at a time. The consumer must retain the result for
  the following output pass. On timeout retire the source and discard the
  pass. Never overwrite the source while the GPU may still read it. Measure
  the whole sequence separately from the final command. Queue synchronization
  can cost more than this stage saves.
* HDRTemporalUpscalePass takes standard opaque depth, an unjittered world to
  clip transform and the applied raster shift in input pixels, positive right
  and down. Depth and color must use the same jitter. Reset on a cut or
  origin change. Recreate after resize or abandonment. Motion accounts for
  camera movement over static geometry only. Exclude dynamic scenes until
  independently moving objects, transparent surfaces and history rejection
  are validated.

Run the three GPU suites with
`swift test --filter 'StaticDrawCullingPassTests|SerialMetal4SpatialPassTests|HDRTemporalUpscalePassTests'`.
Record unsupported skips separately. Hardware readback and offscreen parity
cannot qualify display cadence, visual stability or a default backend change.
