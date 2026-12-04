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
stage/upload duration, logical mesh bytes, and a per-request receipt through the first positive
drawable presentation timestamp. Request-to-stage, stage/upload duration, request-to-scene-command
commit, and request-to-presentation are distinct phases; presentation is not a person-visible
measurement.

The native host keeps a bounded receipt per accepted request and mesh revision. It records the F5
request time, stage completion and stage/upload duration, the commit time for the drawable that had
the earliest usable presentation timestamp, and that actual timestamp. The host time is read from
Metal's `presentedTime`; zero means the drawable was not presented or its frame was dropped. A zero
time resolves that attempt and leaves the request eligible for a later drawable. Positive timestamps
are compared by presentation time, not callback delivery order. Before emitting a receipt, every
still-pending tracked drawable with a command commit time at or before the candidate presentation
time must resolve. More precisely, it uses a conservative lower bound sampled immediately before
`command.commit()`; any pending drawable whose lower bound is at or before the candidate timestamp
may still have appeared first. The host keeps observing until it gets a positive candidate, then
waits for any earlier-capable pending callback before finalizing. This uses the shared host-time
basis from Metal `presentedTime` and `CACurrentMediaTime`; later commits cannot be earlier
presentations. An invalid or inconsistent timestamp on an earlier drawable, or exhaustion of the observation budget before that drawable is
resolved, suppresses first-presentation timing. No-draw frames do not advance the receipt. Four
queued requests, eight unpresented revisions and eight total pending or buffered drawable
observations are the maximum retained state. A missing callback remains pending until a later scene
drawable exhausts that bounded state; the host does not expire it and guess. See Apple's
[`MTLDrawable.presentedTime`](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime),
[`addPresentedHandler(_:)`](https://developer.apple.com/documentation/metal/mtldrawable/addpresentedhandler%28_%3A%29),
and [`CACurrentMediaTime()`](https://developer.apple.com/documentation/quartzcore/cacurrentmediatime%28%29)
documentation. A rejected or unchanged request does not replace an earlier accepted receipt.

The preview remains experimental and sample-oriented. It does not add a general editor, watcher,
manifest runtime, asynchronous asset streamer, or production readiness claim. The receipt starts
at F5, excludes any cook work completed before that request, and measures drawable presentation,
not the appearance of pixels to a person. Manual visible confirmation remains separate.

## Validation

The original preview path was based on engine commit `73fcbdeb0341b463a362feda14920c793dd1fc5e`
and `main` commit `6b4be6ead3d964ce927ea454dbb670afadc1a8ab`:

- `swift test` passed: 260 tests, zero failures. The manual-preview Metal integration case waited
  for an old draw to retire, updated both placements for one handle, preserved the unrelated prop
  pixels and game snapshot, and rejected staged errors, identity changes, multiple changes and
  overlap-budget overflow.
- `swift build -c release` passed.
- The standalone `Samples/PinnedScene` Release build passed with its exact package pin resolving to
  this revision. Its seven game-state tests passed. `Scripts/check.py` and all three
  `test-manual-preview-preflight.py` cases passed against the pinned executable.
- Headless `--play-check`, `--overlay-layout-check` and `--play-render-check` passed. The objective
  completion changed pixels, reset restored them, and the layout check reported a 14.79:1 minimum
  text contrast ratio.
- `python3 Scripts/test-capabilities.py` passed 39 checks.
- `swift run -c release aegis-benchmark 320 200 20` passed on Apple M1 Max. It measured the generic
  direct-SDR offscreen route (GPU median 0.11 ms, p95 0.12 ms; CPU submission plus GPU wait median
  0.37 ms, p95 0.42 ms). This workload does not measure preview staging or visible cadence.

The receipt refinement was committed as `e97b781` and validated on combined head
`caa6c13f108fee403524918979bf44d7e38b2eef` after merging `main` commit
`44afa3e999ed058be9e387b502b299c0a64cabaa`:

- The full `swift test --jobs 2` suite passed 260 tests on the combined head. The focused receipt
  tracker suite passed 10 tests and `NativeStreetMeshStreamTests` passed 3 tests before the main
  refresh; both suites are included in the 260-test combined run.
- `swift build -c release --jobs 2` passed on the combined head. Capability and ADR checks passed 39
  and 8 tests after the documentation update.
- The existing pinned sample executable passed the three manual-preview preflight cases and
  `Scripts/check.py`. Its exact engine pin is still `73fcbde`, so these sample checks cover the
  preflight and game-state paths, not the new receipt tracker.

No native foreground window was opened. Visible F5 behavior, physical Metal residency and
cook-to-visible latency remain unverified. The upload-allocation failure rollback path was reviewed
in source but was not fault-injected. The #61 manual keyboard and resize checks remain open and were
not treated as passed.
