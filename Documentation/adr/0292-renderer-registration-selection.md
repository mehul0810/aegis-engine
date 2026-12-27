# ADR 0292: Select renderer registrations and draws from one catalog

## Decision

For [#132](https://github.com/mehul0810/aegis-engine/issues/132), the
[scene sample](../../Examples/SceneDocumentConsumer/README.md) uses the
existing `TechniqueCatalog` twice. First it chooses the set of meshes to
upload. Then it selects a draw that can run with those registrations.
Previously the fallback test only changed an availability flag while both
meshes remained resident.

The sample calibrates each set on the same Metal device, queue type, sRGB
format, target and input before making a local selection. The four entries
last for this process only. Each measurement binds the engine revision,
synthetic workload and a scope derived from the revision, fixture digest
and device/OS digest. The v1 device name remains a display label. The
registration cost is logical bytes. Draw cost is indexed triangle count
and the benefit is three fewer triangles submitted when LOD is selected.
These values confer no other hardware or production qualification.

Selection is provisional until `SceneSnapshotRenderer` admits the actual
resident and upload charges atomically. The fixture deliberately holds a
competing resident lease that leaves one byte too little for both meshes.
Only the expected resident-phase denial with an unchanged ledger allows
fallback. The sample registers the full mesh alone and verifies its image.
Other failures propagate. After the competing lease retires, the optional
mesh must return and reproduce its calibration exactly. The sample rejects
stale or unknown common requirements even for the baseline.

## Bounds and evidence

One 320×180 BGRA8 sRGB target, one instance, one draw per frame, two
calibration frames and three decision frames. The sample allows 4 MiB
resident, 4 MiB staging, 8 MiB combined estimates and four leases. A
separate 4 MiB target ledger and a 230,400-byte shared readback buffer
stay live across these five submissions. Both ledgers must drain. This
counts explicit charges only. No driver or OS pressure is inferred.

Use the sample's `--technique-report` check to verify a committed archive.
The 1 MiB report includes the executable identity, both decisions and their
reasons, the ledger peaks, and three tightly packed images. The sample
hashes the same bounded mesh bytes it passes to the asset catalog. The
runner checks this digest against the staged input. The consumer
process, including its other existing scene checks, must finish within
120 seconds and stay within 512 MiB peak RSS. The timing excludes SwiftPM
compilation. The shared phase runner enforces
the deadline and bounds stdout before JSON decoding in both modes.
`Scripts/test-clean-room-consumer.py` checks altered receipts without a GPU.

The sample remains offscreen and engine-owned. The default renderer,
catalog schema, pinned packages and maturity records stay unchanged.
Automatic rollout, independent consumption, physical presentation and
additional hardware tiers still require separate evidence.
