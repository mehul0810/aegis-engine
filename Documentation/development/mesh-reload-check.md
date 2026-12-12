# Mesh reload check

This diagnostic supports [resource accounting work](https://github.com/mehul0810/aegis-engine/issues/4).
A zero lease count alone cannot establish a stable process footprint.

## Workload

Use a release consumer with two local V2 binary meshes of about 12 MiB each.
Keep one required sector and one optional sector in a two-entry
`WorldSectorStream` with one concurrent loader. Use the same files for both
revisions. The original inputs remain outside this repository.

- Reserve 32 MiB per sector, 64 MiB for decode and 128 MiB total.
  Read through `StaticMeshPack.read(from:decodeBudget:estimatedDecodePeakBytes:)`.
- At 64 MiB resident, trim the optional sector. Require two low-water
  samples at 32 MiB with a 50 ms cooldown before restoring it. Wait 50 ms
  and 100 ms between the three updates in each cycle.
- After each update and load drain, check the required payload, resident
  count and leases. Sample process physical footprint separately. Stop at
  512 MiB or on a reported system pressure warning or critical event.
- After 180 seconds, empty the stream and verify zero leases and estimated
  bytes. This exercise measures samples after each drain and can miss
  transient peaks inside the decoder.

## Local observations

On a 32 GB M1 Max running macOS 27.0.1, revision `9e8fd6a` stopped at
544,064,640 bytes after 36 cycles. Decoding a previously loaded buffer
stayed flat while repeated file reads reproduced the growth. The exact
allocator mechanism was not established.

Revision `65dac06` fills one preflighted buffer and probes for a trailing
byte. In 180.15 seconds it completed 884 cycles, peaked at 58,196,664
sampled bytes and finished at 57,672,376 bytes with zero leases.
The engine estimate peaked at 134,217,728 bytes. These measurements
overlap and must never be added.

All 2,653 system pressure samples were unknown. The policy used engine
estimates. OS-driven recovery, GPU allocation under sustained gameplay,
native presentation and behavior on other hardware remain open.
This local run does not qualify a capability for release.
