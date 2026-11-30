# 0053 — Load game-selected sectors asynchronously

## Context

The synchronous sector window validates a game-selected active set, evicts
unrequested payloads, and keeps partial progress after errors. Loaders can
block the caller. The resident byte limit also needs to include outstanding
work when the game changes direction faster than a loader can respond.

## Decision

Offer an opt-in `WorldSectorStream` actor with the same request validation
and coordinate storage as the synchronous window. A game supplies ordered
requests and an asynchronous, Sendable loader. The maximum concurrent
loads bounds worker count. Whether a request is resident or pending, its
declared cost counts against one active-set byte budget.

A new valid set evicts unrequested residents and cancels obsolete tasks.
Cancellation is cooperative. Keep the reservation until the loader returns
and discard the result, even if the same ID is requested again. Queue a new
attempt only when its slot and bytes fit. A failed current load leaves valid
residents intact and exposes the error. The game explicitly requests retry
when appropriate. Invalid requests leave the current state intact.

## Evidence and limits

`aegis-benchmark --world-stream-check` traverses a synthetic route with
two configured load slots and a three-sector combined budget. Regressions
gate an obsolete task, verify that its bytes remain reserved and verify
that reporting the same failed request does not spin up retries.

These are declared logical costs. Loader scratch storage, caller-retained
payloads, GPU uploads and display deadlines have separate lifetimes. The
existing native route uses the synchronous window. Native prefetch, missing
sector behavior, hitch captures and GPU retirement integration remain open.
