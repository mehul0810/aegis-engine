# Adaptive texture detail replacement

[#101](https://github.com/mehul0810/aegis-engine/issues/101) adds an opt-in
serial texture slot using the existing snapshot mip geometry, opaque
linear/sRGB reduction and shared resource ledger. It does not replace the
default full-chain material upload, the setup-time slope/roughness path, or
the cross-asset sector generation owner.

Cook an opaque color or linear RGBA8 map offline with the bounded
`TextureDetailManifest` and store each tightly packed level independently.
The manifest binds a nonzero content revision to the existing floor-halved
dimensions; the consumer validates source identity/checksum and file
framing before reading exactly the expected bytes. This representation is
not an alpha-coverage cooker, compressed block format or a new archive.
Normal/scalar samples remain linear; use the shader's existing map
interpretation. A low-resolution suffix includes all levels down to 1×1,
maintaining valid mip sampling while larger levels are absent.

Create `TextureDetailResidency` on a serialized setup/streaming executor
with that mandatory suffix and a shared `ResourceResidencyBudget`. Its
baseFirstLevel is also the coarsest permitted quality floor; demand beyond
it is rejected even under pressure. Its
logical cost is the resident suffix, not a full-chain allocation. Supply
conservative estimates for resident and staging overlap; the staging
estimate must cover resident allocation plus logical upload bytes. Check
the resulting Metal allocatedSize against the reserved resident estimate
before uploading or committing the generation. An oversized allocation is
discarded; transient driver allocation on refusal is not a measured bound. File
loads and actual Data backing storage are caller-owned, separately bounded
before allocation. The subresource upload is synchronous on this executor;
do not call it from a production draw loop.

Use `observeDemand` for repeated stable observations of a game-selected
detail level. It delays ordinary coarsening/recovery and coarsens promptly
under pressure. `request` is the explicit override. Changed demand
invalidates the old token immediately; identical pending requests do not
admit another request. Decode only the requested suffix and supply its
ordered levels to `publish`. An invalid token, incomplete suffix, allocation
failure, or ledger refusal leaves the old binding intact. No stale
completion can overwrite the current binding. Cancellation of external
loading remains the caller's responsibility.

Before an unsubmitted Metal command, obtain `texture(for:)` and bind it
through the existing direct material texture slot or a caller-owned
`MaterialTextureBindings` table for that generation. Use an appropriate
sampler, and never retain a naked texture beyond its command's lifetime.
The immutable allocation and its lease are kept by the command completion
handler, including after a successful replacement. A replaced generation
moves to the existing retirement phase; its charge remains until the last
command owner/handler releases it. The candidate must fit with the prior
allocation still charged. A retirement phase refusal also keeps the
old binding. No resource is modified in place during sampling.

Regression source covers odd dimensions, invalid/missing levels, stale
demand, failed staging/retirement admission, command-held old generation,
retry, pressure and return of charges. The owner waived manual tests/builds;
none were run for this draft. Independently pinned scene integration,
multi-map/material generation atomicity, physical allocator/high-water,
upload/timing/visual transitions and equivalent normal/color appearance
during traversal remain open. The caller owns device estimates and content
priority; this slot is not a virtual texture system, renderer-global
automatic policy or production qualification.
