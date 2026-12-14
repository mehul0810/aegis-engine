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
estimated job charge is the advertised byte count plus two 64 KiB scratch
buffers. EngineJobSystem admission and its queue limits apply. Submission order is the default.
Callers can reserve user-initiated queue slots and enable prioritizesQoS for
bounded priority dispatch with oldest-ready service every fourth dispatch.
All priorities share the same byte ceiling.
Cancellation removes a queued job. Executing work checks cancellation between
chunks, although a synchronous OS read already in progress cannot be
interrupted. Returned Data and the stored index are owned and budgeted by
the caller after a job retires. This estimate does not include allocator,
hashing, cache or filesystem overhead. Do not sum it with physical footprint.

An index entry may identify a byte range in a regular package file, whose exact
file length is checked at open. Range offsets and lengths are bounded before
opening the root. Raw entries require equal stored and decoded lengths. LZFSE
entries use the system Compression framework with bounded 64 KiB input and output
chunks. The authenticated range includes the SHA-256 of the compressed bytes.
The decoded size is capped by the index and the digest is checked over
decoded bytes before returning. Incomplete streams, trailing data, over-expansion
and checksum mismatches fail closed. Package structure and index authenticity
remain the caller's responsibility.

An optional ContinuousClock deadline is checked before submission, at dispatch,
between reads and decode steps and before returning. One timer per admitted timed request
cancels queued work on expiry, even while workers are occupied. A synchronous filesystem operation
cannot be interrupted and may return after the deadline. Neither case returns
asset bytes after expiry.

Missing entries, open failures, changed sizes and hash mismatches fail closed.
The system does not mount network storage or load game rules. It does not
replace game-provided discovery or impose a global world size.

## Evidence and remaining work

AssetFileStoreTests exercise valid 100,000-byte input, invalid manifest paths,
final and intermediate symlinks, size and digest mismatches, cancellation
while queued, and recovery after admission. The test fixture is synthetic.
This is one portable/native baseline. Representative cooked assets, cold storage
tail measurements, storage API comparisons,
deadline behavior during blocked I/O, competing priorities under load and an
independent pinned consumer remain open.

## Cooked mesh diagnostic budget

Use the same 64×64 three-map binary mesh for standalone and LZFSE range reads,
two warmups and 60 serial samples per path. Require exact decoded mesh equality,
a 1 MiB job reservation ceiling and zero remaining reservations. Report p95 and
maximum end-to-end read and mesh parsing times in microseconds, and count combined
samples over 16.67 ms. Timings are diagnostic on a warm filesystem. They exclude
presentation, cold storage, GPU transfer and the system decoder's private workspace.

## Storage path selection

The caller can index multiple representations of the same cooked asset using
separate IDs and the same authenticated decoded length and digest. Choose a
representation before dispatch, using observed latency for that storage and
priority class. An integrity error must never authorize a different payload.
Keep speculative work off the deadline path. Reserve queue slots for foreground
work and retain staging charges until upload retirement. A saturated memory
budget may still reject a foreground job.

At engine revision `52b81f6bf963bbbb23da35c9f4c069f300f89e44` on an M1 Max,
the warm 4 MiB CPU-destination comparison alternated 64 samples per API after
two warmups. Reads included SHA-256. The p95 was 1.981 ms for pread and
2.063 ms for Metal I/O. The latter missed the predeclared 10% improvement
threshold. Keep the descriptor path for this workload. Direct GPU delivery
and cold storage remain unmeasured.

Run `swift test --filter 'AssetFileStoreTests|BinaryStaticMeshPackTests|EngineJobSystemTests'`
for the public fixtures. The separate private route and its data remain with
the consumer. A warm synthetic result does not predict concurrent decompression.
