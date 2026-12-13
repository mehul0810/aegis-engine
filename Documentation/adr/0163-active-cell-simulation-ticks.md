# ADR 0163: Run bounded active-cell simulation ticks

## Status

Proposed for the experimental Core entity store in issue #12, with game-owned cell
selection complementing issue #11. This does not qualify either issue for Level 3.

## Context

The internal entity registry indexes game-selected cells and supports deferred
entity destruction, but game code could not consume this storage or run a
bounded fixed tick across an active window. World positions are absolute
`Double` metres, while physics and rendering may use different local origins.
The engine must not impose a world-wide extent or entity-count limit.

## Decision

`EntitySimulation` exposes a single-owner synchronous store and registry-local,
generation-checked identities. The caller selects store capacity, maximum
cells, candidate work, mutations, queued destroys, active cells, local origin,
coordinate tolerance and the fixed tick interval. A store permits at most
10,000 entities, inherited from the existing experimental registry. Games may
partition work into multiple stores and own the lifetime of global identities.
The clock remains game-owned. The caller invokes one tick for each step it
chooses to service from `FixedStepClock`.

Before allocating the active snapshot, the tick rejects duplicate cells and
preflights the combined member count. It visits requested cells in caller order
and members in slot order. Active entities retain their absolute pose and also
include a position relative to the caller's selected origin. A local conversion
failure rejects the entire tick. The synchronous callback returns a bounded
batch of at most one complete state replacement or destruction per identity.
The store validates the entire batch and then applies it. Successful ticks drain
the deferred destruction queue afterward, revalidating each identity. Failed
ticks leave registry state, tick count and the queue intact. Callback side
effects outside this store are owned by the caller and cannot be rolled back.
Reentrant store mutation from the callback is rejected.

## Consequences and limits

Queries use the existing cell index. Work grows with the selected cell members,
including dormant members, and sorts each selected cell by slot. Snapshot and
mutation storage are bounded by the selected store and tick limits. This is not
a general component query system, an entity migration service, a cross-thread
scheduler, or an atomic transaction over physics and streamed render resources.
The game owns activation and sector readiness and must avoid committing cell
transfers until its other systems can accept them. Handles are registry-local
and do not replace persistent game-owned IDs. Update code and other systems can
have side effects that this store cannot roll back.

A callback receives the pre-update snapshot. Changes are visible on the next
successful tick. Queued destruction is applied after the returned mutations, so
a destroy of the same entity in the mutation batch makes the queued command
report a stale target. Failed ticks do not consume queued commands. The owner
must choose how to retry a failed tick and how to handle clock time already
accounted for by its own `FixedStepClock`.

## Validation and reconsideration

Tests cover 10,000 registered entities with 128 selected candidates, ordered
cell transfer, floating-origin rebasing, stale handles, queue cancellation,
reentrant calls, and failed tick recovery. This demonstrates bounded functional
behavior, not runtime performance or a production game integration. Measure
same-workload throughput, tail latency, allocations and churn in a pinned game
before qualifying a supported workload. Revisit the per-store limit and public
API when component types, cross-sector activation and stable game identity have
concrete consumers and matching budgets.

## Typed component lookup

Create one `EntitySimulation.Components<Value>(in: simulation)` per consumer
column. Call `set(_:for:)` between ticks, then read `column[item.entity]` while
iterating `tick.activeEntities`. This preserves selected cell and slot order
without scanning the column. Reads check both owner and generation. A retained
tick is a pose snapshot and does not snapshot components.

Each column holds at most one entry per registry slot. The consumer bounds the
number of columns and value sizes. Use lightweight values and remove them with
`set(nil, for:)` before destruction if prompt release matters. Destroyed handles
immediately read as absent, but their values can remain until overwritten or the
column is released. Reference-type contents are outside tick rollback.

The release scale test includes one sparse column lookup per active entity and
one canceled destruction per tick alongside transfer and churn. Compare only
runs of this same workload.

## Indexed two-column query

For repeated joins, create an index with `simulation.queryIndex(for: tick)`,
then call `simulation.query(first, second, in: index)`. Index construction
uses O(active) space and time. Each join visits the smallest of the tick's
active count and either column's stored entry count, then sorts matches into
the tick's cell and slot order. Stale entries count toward the work bound.
A column or index from another store is rejected. The index retains a tick
snapshot, while component values are live. A destroyed or recycled handle
does not match an old index. The two-column API does not provide persistent
identities, parallel scheduling, or a general predicate planner.

## Mapping game-owned persistent IDs

`PersistentIdentities<ID>` maps game-owned IDs to live entities in one store.
The game persists IDs and decides global uniqueness across stores. Bind and unbind
between ticks. A live ID cannot be bound to two entities in the same mapping.
A destroyed entity stops resolving immediately. Binding a reused slot replaces
its stale binding. Storage is bounded by one binding per store slot, including
stale entries, and the caller bounds the number and size of maps and IDs.
The map does not serialize game state or perform cross-store migration.

The replay test compares a 90-tick ordered activation and cell-transfer trace
between fresh stores using the game IDs. The release indexed join scale fixture
uses 10,000 registered entities with 128 and 1,024 active entities, two dense
columns, 20 warm-up ticks and 100 measured ticks. Each timed tick constructs
one index and joins once, including test assertions. Candidate work is capped
at the active count. Results are diagnostic and do not establish a frozen frame
time budget or represent a pinned consumer.

## Read-only snapshot work

A join declares two read-only component inputs. The owner builds the snapshot
and is the sole writer. Use value-semantic Sendable inputs and a pure transform
without shared mutable captures. One partition runs serially. All nonempty jobs
use EngineJobSystem with explicit work and memory admission. Failed admission
or a transform error cancels siblings and publishes no partial result. The
owner must validate handles and tick freshness before applying any output.
An owner can explicitly retry a pure operation serially after admission fails.
Do not await work from within the same worker pool.

For the local M1 Max release check, freeze the joined tick and churn profiles
above at p95 <= 1 ms each for 128 and 1,024 active rows out of 10,000.
Require exact serial/parallel order and values, no partial result on denial,
and exact same-build replay. This diagnostic allocation of a 60 Hz tick is
specific to these fixtures. It does not qualify consumer performance. Keep
parallel execution opt-in until #159 measures representative SIMD and locality
tradeoffs. Cross-system conflict scheduling is outside this two-input API.
