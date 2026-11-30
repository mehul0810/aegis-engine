# ADR 0035 — Checked Metal bindings for the serial street plan

The pass plan describes the logical use of depth, output, optional HDR radiance and readback. Add typed
Metal bindings for those roles and validate them once against the checked allocation plan. Scene pass
creation and copying use the validated resources and layout directly.

The benchmark accepts dedicated private two-dimensional render textures and an exact-size shared
readback buffer on one device. It rejects incorrect roles, dimensions, sample counts, mip levels,
storage or usages. Texture views, buffer-backed textures and heap-backed resources are outside this
contract. The caller retains the bindings until its serial command completes. Resource reuse across
overlapping frames, allocator ownership and a native drawable contract remain separate.

The Metal regressions compare bound and direct output in HDR and SDR and exercise invalid bindings.
