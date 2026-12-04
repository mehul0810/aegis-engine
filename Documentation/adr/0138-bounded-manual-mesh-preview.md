# ADR 0138: Bounded manual mesh preview in the native street host

## Status

Accepted for issue #55 (2026-12-04). This records an opt-in native preview path; it does not
qualify visible presentation, physical residency, or a stable game SDK.

## Context

The pinned scene can load a bounded static mesh table at startup, but an author must restart the
sample to inspect a recooked mesh. The existing `StreetMeshReplacementSession` already owns
registered-mesh replacement, logical overlap accounting, and retaining command lifetimes for the
native street renderer. Issue #55 needs one author-triggered replacement in a running sample while
leaving the game-owned scene state and unrelated mesh registrations intact.

The reusable renderer generation contract belongs to issue #95. A filesystem watcher, a general
asset registry, multiple changed handles in one transaction, and changes to scene layout are
outside this slice.

## Decision

Add an optional `NativeStreetScene.ManualMeshPreview` callback. It synchronously returns a fully
decoded and validated replacement table when the user requests preview. The native sample exposes
that request as F5 only when launched with `--manual-preview-dir`; it does not watch the directory.

Require the staged scene to keep resource IDs, camera, and placements unchanged. The table must keep
the registered handle set and renderer table policy; at most one mesh may differ from the active
table. The street host uses the existing `StreetMeshReplacementSession` to check the configured
old-table plus candidate-mesh logical overlap budget before uploading. It waits for both active and
retired commands to finish before staging, then replaces the one registered handle between frame
submissions. A staging, validation, budget, or upload failure keeps the active mesh and scene.

The pinned consumer reads only its fixed `scene.json`, `left.mesh.json`, and `right.mesh.json` names.
It bounds scene JSON at 8 KiB and each JSON mesh pack at `StaticMeshPack.maximumBytes`, rejects
symlinked and special files, validates the complete staged scene and table, and does not accept
arbitrary asset paths from the scene. A headless preflight command exercises this loader separately
from the native window.

## Alternatives considered

- Add a file watcher. Rejected because the requested slice is manual, avoids background work, and
  should update only when the author explicitly chooses to preview.
- Replace the complete renderer or introduce cross-resource generation handles. Deferred to #95;
  this path needs one mesh replacement and can use the existing street renderer owner.
- Apply multiple changed handles sequentially. Rejected because a later upload failure would leave a
  partially updated table. One handle keeps the adoption atomic within the existing API.
- Allow camera or placement edits in the same preview. Deferred because the acceptance target is
  mesh recooking with game state preserved; scene edits need a separate transaction contract.

## Consequences

The engine bounds the synchronous upload overlap with a caller-declared logical-byte cap and a
16 MiB maximum preview cap. This accounting excludes driver metadata, pipeline state, render
targets, process memory, and physical Metal residency. The native main-thread staging/upload may
stall one draw, so authors should keep the staged packs small. The sample reports a rejection reason,
stage/upload time, time to first frame commit after F5, and logical mesh bytes. These timings stop at
command submission and do not claim cook-to-visible latency.

The preview remains experimental and sample-oriented. It does not add a general editor, watcher,
manifest runtime, asynchronous asset streamer, or production readiness claim.

## Validation

Pending final issue #55 validation. Record the exact tested revision, headless preflight results,
native frame-boundary/resource-retirement evidence, and any unverified visible behavior here before
merge.
