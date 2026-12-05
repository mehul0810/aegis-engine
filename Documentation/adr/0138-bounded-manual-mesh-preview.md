# ADR 0138: Bounded manual mesh preview in the native street host

## Status

Accepted for issue #55 as an engine prerequisite (2026-12-04). This ADR defines an opt-in native
mesh preview API and a bounded drawable-presentation receipt. It does not qualify a pinned game
consumer, a stable SDK, visible presentation, or physical residency. The standalone `PinnedScene`
consumer remains on its durable main-branch engine pin in this change; its preview integration is
deferred until the actual canonical squash commit for this prerequisite exists.

## Context

`StreetMeshReplacementSession` already owns registered-mesh replacement, logical overlap accounting,
and retaining command lifetimes for the native street renderer. Issue #55 needs a manual, bounded
replacement that preserves the last good table when staged data is invalid or an upload is rejected.
The reusable renderer generation contract belongs to #95. This slice must be testable without making
the engine feature depend on a sample commit that a squash could discard from `main` ancestry.

## Decision

Add an optional `NativeStreetScene.ManualMeshPreview` callback. A game supplies a caller-declared
maximum logical overlap and a main-actor closure that returns a fully decoded and validated
`SceneMeshResourceTable` on request. The native street host recognizes F5 only for scenes that
provide this callback; no filesystem watcher is added.

Before staging, the host waits for active and retired mesh commands to finish. The candidate must
preserve the registered handle set and table policy, change no more than one mesh, and leave scene
placements and game state alone. The host uses the existing `StreetMeshReplacementSession` to check
the old-table plus candidate-mesh overlap cap, then adopts the replacement between frame submissions.
Staging, validation, budget, or upload failure leaves the active table and game snapshot unchanged.

The native host assigns bounded request IDs and reports staging, upload, commit, and drawable
presentation as distinct phases. The request clock starts at F5 and uses `CACurrentMediaTime`; a
receipt uses Metal `presentedTime`, not callback delivery order. Zero presented time resolves a
dropped attempt and leaves the request eligible for another drawable. The tracker waits for pending
drawables that could have presented earlier before reporting a receipt. An invalid earlier timestamp
or exhaustion of the bounded observation state suppresses timing rather than guessing. Queue depth,
unpresented revisions, and pending or buffered drawable observations have fixed limits. The receipt
measures drawable presentation after the request; it excludes work completed before F5 and does not
measure when a person sees changed pixels. See Apple's [`MTLDrawable.presentedTime`](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime),
[`addPresentedHandler(_:)`](https://developer.apple.com/documentation/metal/mtldrawable/addpresentedhandler%28_%3A%29),
and [`CACurrentMediaTime()`](https://developer.apple.com/documentation/quartzcore/cacurrentmediatime%28%29) documentation.

The pinned `PinnedScene` consumer stays on its current durable main-branch revision and does not call
the new API in this PR. A dependent consumer change can pin the actual canonical squash commit after
it exists, then build and preflight from a clean checkout.

## Alternatives considered

- Add a file watcher. Rejected because the requested engine path is manual and should not perform
  background asset work.
- Replace the full renderer or add cross-resource generation handles. Deferred to #95; one mesh can
  use the existing street renderer owner.
- Apply multiple changed handles sequentially. Rejected because a later upload failure could leave a
  partially updated table.
- Integrate `PinnedScene` in this PR against its own feature commit. Deferred because that pin would
  not be durable after a squash merge.

## Consequences

The preview caps overlap at a caller-declared logical byte count, with a 16 MiB maximum. It excludes
temporary decode allocations, driver metadata, pipeline state, render targets, process memory, and
physical Metal residency. Staging and upload are synchronous on the native host and can stall a draw.
The API remains experimental and has no pinned standalone consumer in this change. Hardware-visible
acceptance and cook-to-visible latency remain separate checks.

## Validation

`NativeStreetMeshStreamTests` exercises command retirement, a one-mesh adoption, invalid-input
retention, both placements sharing the replacement, unrelated meshes, game state, and logical overlap
bounds. `NativeStreetSceneTests` checks the initial table bound. `ManualMeshPreviewReceiptTrackerTests`
checks request/revision attribution, ordering, retries after dropped drawables, rejection, and bounded
tracking behavior. Hosted verification builds the standalone sample against its unchanged exact main
pin; that check validates the baseline consumer only, not its use of the preview API.
