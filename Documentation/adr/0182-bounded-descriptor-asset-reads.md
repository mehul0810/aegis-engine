# ADR 0182: Read indexed cooked assets relative to an authorized directory

## Status

Experimental baseline for issue #144. This does not qualify its production
storage or performance gates.

## Contract

The game supplies an immutable index of opaque IDs, relative paths, exact
sizes and expected lowercase SHA-256 digests. Each store holds at most 1,024
entries. Individual payloads are at most 16 MiB and paths at most 1,024
UTF-8 bytes in 32 components. Absolute paths, empty components, dot traversal,
NUL bytes, malformed digests and duplicate IDs are rejected before opening
the root.

The game authorizes the root and authenticates the index. The reader opens a
directory descriptor once, opens each component relative to that descriptor
without following symlinks, and accepts only a regular final file. The final
size is checked before and during bounded 64 KiB reads. Digest validation is
required before bytes are returned. Caller authorization of the root includes
its ancestor path. The reader does not verify package signatures or protect a
mutable, untrusted index.

Reads use the existing bounded EngineJobSystem and caller-selected QoS. The
estimated job charge is the advertised byte count plus one 64 KiB scratch
buffer. EngineJobSystem admission and its queue limits apply. Queued
candidates retain scheduler submission order across QoS classes. QoS is an
execution hint, not prioritized admission.
Cancellation removes a queued job. Executing work checks cancellation between
chunks, although a synchronous OS read already in progress cannot be
interrupted. Returned Data and the stored index are owned and budgeted by
the caller after a job retires. This estimate does not include allocator,
hashing, cache or filesystem overhead. Do not sum it with physical footprint.

Missing entries, open failures, changed sizes and hash mismatches fail closed.
The system reads cooked bytes and intentionally does not interpret archives,
decompress data, mount network storage, or load game rules. It does not
replace game-provided discovery or impose a global world size.

## Evidence and remaining work

AssetFileStoreTests exercise valid 100,000-byte input, invalid manifest paths,
final and intermediate symlinks, size and digest mismatches, cancellation
while queued, and recovery after admission. The test fixture is synthetic.
This is one portable/native baseline. Representative cooked assets, physical
read and decode tail measurements, storage API comparisons, decompression,
deadline behavior during blocked I/O, competing priorities under load and an
independent pinned consumer remain open.
