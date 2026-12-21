# ADR 0228: Keep actor progress and consequences in one world page

An observation can expire while a task is suspended. A relationship may
outlive both. Encoding a task cursor in an observation would conflate those
lifetimes. Saving it separately could leave a reply queued without its
associated relationship after interruption.

## Decision

Extend the [world page](../development/world-state.md) with an opt-in
actor section. Keep one current task and its monotonically increasing ID
per participating actor. Compare the exact token before moving a step or
committing a game-defined relationship. Preserve the last issued ID after
completion. Retain the existing event queue and storage transaction.

## Consequences

Fourteen records at 160 bytes each plus one count word consume 2,248 of
the remaining 2,344 bytes. Existing page capacities stay unchanged.
Further expansion requires a new storage decision. Only one region commits
at a time. Games own eviction, schema migration, task semantics and stable
identity. A page does not move an actor between independent save owners.
