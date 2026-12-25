# Transactional detail cadence receipts (#131)

The existing [simulation relevance policy](../adr/0220-simulation-relevance.md)
selects mandatory detail IDs and optional detail work from one owning entity
tick, using the existing OptionalWorkOrchestrator grant, distance,
prediction, visibility and overdue service age. It deliberately leaves
`lastDetailTick` to the caller. Updating that timestamp before a tick's
mutation batch has been accepted can falsely delay work after a refused tick.
It can also carry timing into the wrong entity after a registry slot is reused.

`EntitySimulation.DetailReceipts` links that selection to an actual accepted
tick and the consumer's existing PersistentIdentities map, without adding a
second scheduling algorithm. Use one serialized service per consumer detail
lane (such as animation refresh or CPU decision refresh) and split the shared
optional workload budget between lanes. A combined lane may instead report
an entity only after its selected refresh operations succeed. Mandatory
fixed-step gameplay and collision remain outside this detail receipt.

1. In the existing tick callback, call `prepare(in:grant:now:maximumOptional:
   nearDistance:distantInterval:observe:)` once. Observe game-owned relevance
   facts for each active entity; persistent IDs and prior accepted ages are
   resolved against the store. Existing selector ordering and grant checks
   are unchanged. Invalid or duplicate IDs refuse the whole detail plan.
2. Perform the admitted work and call `report(_:in:completed:)` before
   returning the tick mutations. Report only successful selected IDs;
   omitted optional IDs receive no cadence credit. All critical detail IDs
   must be reported even with no optional grant; propagate a mandatory
   failure from the tick callback. Never omit authoritative updates based
   on a detail plan.
3. Only after the store's tick succeeds, call `commit(after:)` with its
   actual TickResult. This applies the completion timestamps at an idle
   boundary before beginning another tick. A rejected tick does not change
   receipt history. A retry at the same logical tick has a distinct bounded
   attempt serial, so it cannot commit the failed attempt's report.
   A duplicate commit or a different/stale accepted tick is refused.

The receipt history uses the existing generation-aware component column
(one bounded entry per allocated slot rather than an accumulating map of
all world IDs); a newly reused slot cannot inherit timing from the old
handle, even if a game reuses its stable ID. Same-ID dormant/active
transitions on the same handle retain age; destroyed or differently
bound IDs are skipped when committing a tick result. On unload into a
different store, the game owns any durable optional timing metadata.
No global world or population ceiling follows from a store's capacity.

Pending selected handles and completion IDs are bounded by the tick's
existing active set. The receipt service does not spend a physics or
streaming grant, dispatch callbacks or roll back the game's external side
effects. Stage consumer changes from a tick until it has been accepted;
retry any refused optional refresh instead of advancing its timestamp.

Regression source covers transactional outer-tick rejection, same-index
retry, expired grant and mandatory floor, partial optional work, duplicate
receipt, dormant/active transitions and recycled/destroyed handles.
No tests or builds have been run for this draft.

Remaining #131 qualification: integrate with independently pinned
consumer animation/navigation workloads under the same shared budgets,
compare authoritative fixed-step outcomes and event order across active
densities, streaming and pressure, record service delays and bounded
promotion cost, and gather physical memory/CPU/GPU/hitch evidence.
No capability promotion follows from this receipt contract alone.
