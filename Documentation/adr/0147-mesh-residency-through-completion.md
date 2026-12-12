# ADR 0147: Track registered meshes through Metal completion

## Context

[Issue #4](https://github.com/mehul0810/aegis-engine/issues/4) needs accounting
across owners. A [sector window](0146-shared-sector-reservations.md) can evict
its CPU payload while an earlier frame still uses the uploaded mesh. The session's
local overlap limit alone cannot tell another session how much capacity remains.

## Decision

An opt-in [mesh session](../../Sources/Render/StreetMeshReplacementSession.swift)
reserves one resident lease per handle, using logical mesh bytes as the estimate.
Its local limits still apply. A session that creates its renderer reserves before
upload. A session adopting an existing renderer charges the supplied matching
table at adoption. The caller must give the session exclusive control of mutations
and track each retaining command before commit.

The renderer owns installed leases. Each tracked command holds the bounded table
of lease references present at submission. Completion or a terminal status poll
releases this hold even if the session has gone away. An externally retained
renderer keeps its own leases. A mesh added after submission has no reference
from that command. Local overlap limits may therefore be more conservative.

A replacement must fit alongside the old resources. After upload and before
publishing the change, the session moves the affected resident leases to
retirement if a command is pending. The ledger checks the entire batch under
one lock before moving any lease. A denied move discards the candidate and
leaves the existing table drawable. No automatic eviction or retry occurs.

The [streamed route](../../Samples/NativeWindow/SectorRoute.swift) uses separate
CPU and mesh budgets. Its mesh ledger allows two tables of eight handles each.
Neither ledger measures driver allocation, process footprint or physical residency.

## Validation

[Metal tests](../../Tests/Rendering/SceneMeshResourceTableTests.swift) cover
shared admission, failed replacement and retry, unchanged pixels, eviction,
and a submitted command outliving its session. [Core tests](../../Tests/Unit/ResourceResidencyBudgetTests.swift)
check atomic retirement with invalid and over-budget batches.

On an M1 Max, the release benchmark with `--offscreen-overlap-check` held
630 logical bytes for single-mesh replacement and 840 for whole-table
replacement. Both returned to 420 after completion. With
`--streamed-sector-route-report`, three 128×128 runs of eight cycles each
matched all 33 measured frame IDs, pixel hashes, handles and logical counts
against three runs of aa84174. Sampled Metal allocation peaked at 966,656
bytes and ended at 802,816 in all six runs. Peak process footprint varied
from 14,435,048 to 14,500,584 bytes before and 14,566,120 to 14,811,880
after. These short synthetic runs cannot establish a performance trend,
pressure recovery or qualification in a pinned consumer.
