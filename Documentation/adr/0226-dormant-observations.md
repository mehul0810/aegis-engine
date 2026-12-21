# ADR 0226: Save observed facts in the same generation as actor state

An actor interrupted during a sector unload should retain its observations
without acquiring knowledge of activity elsewhere. A separate file could
advance past the world state if a write failed halfway through publication.

## Decision

Add an optional, typed observation section to the existing
[world page](../development/world-state.md). Keep the checkpoint store,
checksum, two generations, event IDs and rollback rules. A page without
observers retains the previous format. The opt-in version admits up to
14 full observation sets even when both existing collections are full.
That leaves 2,344 bytes of headroom within the 65,536 byte payload budget. Partition
additional state across caller-owned pages.

The engine checks membership, chronology, coordinate domain, observation
ordering and retention limits. The caller binds the entity to its local
coordinate space and supplies sensing parameters on activation. Actor IDs
and stimulus IDs must retain their meaning throughout the observation lifetime.
Never persist path caches or turn an unobserved event into a sighting.

Use the page as the transaction boundary for [decision exchange](../development/population.md#active-decisions-and-dormant-observations).
An outgoing mind contributes its completed observation snapshot. An
incoming mind ages the previous one. Stage both directions together so
a failed admission cannot drop an outgoing actor. Preserve the caller's
physical roster and the page's activities and relationships.

## Consequences

After dormancy, search resumes with an empty frontier. The [district crossing](../development/living-world.md)
compares a complete short search after restart with uninterrupted play.
This does not guarantee identical arrival ticks for a long incremental
search. See [active search restart](../development/living-world.md#active-search-restart)
for same-tick continuity. Independent game acceptance and representative
population-scale latency remain separate requirements.
