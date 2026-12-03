# ADR 0082: Bounded Metal cube-array upload

## Decision

Provide a synchronous AegisMetal upload for tightly packed RGBA8 cube faces.
The caller chooses linear or sRGB interpretation and supplies a command queue.
The queue's device creates the texture. Validate face size, cube count, exact
input length and total logical mip bytes before creating a Metal resource.
Use Metal's cube-major face order and return only after all mips are ready.

Power-of-two textures use Metal mip generation. The installed Metal device
discarded edge contributions in a 3×3 to 1×1 blit test, so other dimensions use
the existing area-weighted CPU mip builder instead. That builder performs RGB
averaging in linear light for sRGB textures, with linear alpha.

## Evidence and limitations

Native Metal tests cover two independent cubes, six sampled directions, both
color encodings, mip levels and the intended 256-pixel upload size. Additional
checks cover off-axis face orientation through the sixteenth cube, malformed
inputs, one cube, and odd dimensions. Logical bytes
exclude physical allocation and driver overhead. Mips are filtered per face
and do not provide seam-aware cube filtering or a probe capture policy.
