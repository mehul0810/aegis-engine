# ADR 0053: Load game-selected sectors asynchronously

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
default native route uses the synchronous window.

## Native sample

`aegis-demo --async-sector-route` prefetches the adjacent sector payloads,
stops on the loaded side of a seam when the destination is pending, and
keeps the last view during a reset until the start sector is ready. It
uses the regular route controls and shares one preuploaded tile. The first
view uses the bundled start tile, so AppKit can launch synchronously.
The actor handles requests during the route.

`--async-sector-route-check` holds loaders behind deterministic gates
and drives the same scene reducer without a window. It checks forward and
reverse seam stops, a stationary arrival, objective completion, and a
reset whose destination must load. On the M1 Max, the background smoke
presented three drawables in both the async sample and the default control.
Individual GPU uploads, physical memory, visible traversal and frame pacing
remain open.
