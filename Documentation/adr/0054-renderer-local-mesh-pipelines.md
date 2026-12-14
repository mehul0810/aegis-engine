# ADR 0054: Reuse registered mesh material pipelines

## Decision

Offer `shareMaterialPipelines` on a registered mesh table. Use a setup-only
cache scoped to one renderer. The registered mesh path fixes attachment
formats and raster configuration for that renderer, so the exact vertex
and fragment function pair identifies the pipeline. Material colors,
textures and factors are bound at draw time.

The cache only handles registered meshes. The installed materials retain
the states they need after ordinary setup. The offscreen replacement session
keeps the cache for subsequent uploads on the same renderer. Keep the default
setup and legacy decoration behavior. Count requests and calls to the Metal
pipeline creation API separately.

## Verification

The asset report compares equivalent storefront uploads with
`--share-material-pipelines`. The physical Metal test requires byte-identical
SDR and HDR-resolved readbacks and distinct creation counts for textured
and mapped variants. The counters describe application calls. Driver cache
behavior, asynchronous creation and reuse across renderer lifetimes are
additional work.

## Attachment compatibility and first use

The setup key includes the actual color attachment format. A request
for a different format misses even with identical shader names. Failed
creation leaves an earlier valid entry available. Keep at most 32 cached
variants per renderer. Additional misses use direct creation. The report
flags a truncated inventory and the default path still creates directly.
There is no on-disk pipeline archive. Required state creation errors
propagate during setup.

Run `python3 Scripts/test-asset-pipeline-report.py .build/release/aegis-benchmark`.
The first registered draw includes readback. Compare its pixels against
12 repeats, then hash two identical 12-position camera traversals and
compare both sharing policies. Wall measurements include CPU encode,
submission and completion waits. Preserve the original steady-state
no-readback timings separately. The measured workload uses a 256 × 256
offscreen target. A fresh process does not guarantee a cold driver cache.

At `e40c58451f49118cf565f7bfeae446de55670a3d` on Apple M1 Max,
macOS 27.0.1, Swift 6.4 release, four material requests created two
shared pipelines. Loaded setup took 1.064 ms (limit 2 s) and increased
Metal allocation by 196,608 bytes (limit 128 MiB). First draw took
2.976 ms. No frame in either traversal exceeded 33.34 ms (maxima
0.428 and 0.377 ms). Both policies produced the same orbit digest.
The camera route starts after first use. Gameplay hitches on a physical
display remain unmeasured.
