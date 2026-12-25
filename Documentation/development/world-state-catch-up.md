# Shared-budget dormant world catch-up

Issue [#88](https://github.com/mehul0810/aegis-engine/issues/88) — bounded
implementation candidate, not qualification.

The existing WorldStatePage already stores stable entity changes and
ordered timed events. WorldStateGroup already owns the atomic cross-region
checkpoint boundary. WorldStateCatchUp connects those pieces for multiple
selected dormant regions without a new durable format, journal, I/O
mechanism or continuously ticking unloaded regions.

At the game-owned region admission boundary choose the group and explicit
region IDs that need to catch up to a completed simulation tick. Provide a
pure game reducer receiving the region ID, event and previous entity delta.
Choose a total event grant between zero and 64 (WorldStatePage.maximumBatch).
The existing group cap of 16 regions bounds each selection. Reject duplicate
or nonexistent IDs, a target earlier than any selected page, invalid budgets
and groups carrying a game-specific attached simulation snapshot. The latter
must remain with its own simulation validator and checkpoint owner rather
than silently advancing or losing an incompatible attached record.

The selected pages share one grant. For each due event choose earliest
simulation tick, then stable region ID, then that page's existing event ID
delivery order. Contiguous eligible events on a page are handled by its
existing advanceEntities reducer, retaining the current value for later
events on the same entity. A shared grant is not multiplied by page count.
Idle spans advance without event reductions. If grant runs out, do not
advance a page past still-due events. A zero grant can still report which
idle pages have reached the requested tick. Nonselected pages are unchanged.

Result is a staged value copy of the group plus one status per selected
region, sorted by stable region ID. readyForActivation is true only at the
requested tick with no pending due event. Keep the region inactive until
that condition is met; common completed-tick transfers still use the
existing WorldStateGroup.transfer guard. Continue with the returned group
at the same target (or a later target if the game chooses). A pure reducer
must not publish external consequences or mutate other pages: a thrown
reducer abandons the entire proposed group batch, and retry begins from the
same previous group. Cross-region causal interactions and other continuous
dormant simulation require separate game policy, not this reducer.

Publish the returned group only via the existing expected-prior
WorldStateGroup save/Writer contract. Retain its predecessor until durable
publication succeeds; on refusal, discard the staged result and retry.
A partially caught-up group can be checkpointed and reopened; existing
pending event IDs, partial ticks, stable entity identities and atomic
storage are retained without a new format or migration version.
A caller must serialize its publication and activation lifecycle.

This bounds up to 64 reductions per invocation and at most 16 candidate
heads per batch selection (64 batches worst case); compaction and page
copying remain bounded by existing page limits, up to 512 pending events
and 1,024 deltas per page. It does not bound arbitrary reducer complexity
or global world size. The caller allocates grants to independently selected
groups, budgets copy/reducer cost and applies backpressure under load.
No throughput or hitch measurements are claimed.

Synthetic regression source compares continuous and partial catch-up,
same-tick ordering, selected-region isolation, pressure/defer, malformed
selection, reducer refusal and partial durable group reopen. Tests/builds
were not executed for this cloud draft. An independently pinned game still
needs real region activation/teardown, game-specific event validation,
continuous-world reference, migration and physical save/load, memory and
reactivation measurements including disk-full recovery. No capability
promotion or issue closure.
