# ADR 0211: Accept bounded sampled surfaces as optional local content

Use VertexAnimationPack for short, fixed-topology clips that require
evaluated modifier output. Keep skeletons, attachments and live retargeting
on their existing paths. The caller supplies clip meanings, transforms,
appearance and fallback. Load only fully validated data before publishing
any parts to a renderer. Readers reject files larger than 32 MiB.

AVP1 is little endian. Four magic bytes precede UInt32 part count (1–32),
clip count (1–8) and samples per clip (2–120). Each part starts with UInt32
vertex and index counts. It contains UInt16 triangle indices, four bytes
of linear RGB and roughness per vertex, then packed poses in clip, sample,
vertex order. Each pose contains three Int16 millimetre coordinates followed
by three signed normal components scaled by 32767. The final 32 bytes are
the SHA-256 of the preceding bytes. This detects damage and does not
authenticate the publisher. Interpolators must guard cancelling normals.

Keep total vertices at or below 100,000, each part at or below 65,535
vertices and 393,216 indices. Consumers budget GPU buffers separately.

AVP2 inserts two unsigned bytes per vertex between the complete surface
array and the first pose of each part. Divide each pair by 255 to interpolate
two material weights. Reject sums over 255. The remaining weight belongs
to the base material. AVP1 carries no weights. Keep layer semantics in the
consumer so roughness need not double as a material identifier. Both versions
share the same integrity, count and file size limits.
