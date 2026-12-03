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
