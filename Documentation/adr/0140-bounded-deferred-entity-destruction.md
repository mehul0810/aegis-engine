# ADR 0140: Bound deferred entity destruction

## Status

Proposed for the standalone Core prototype in issue #12.

## Decision

The synchronous, single-owner `EntityRegistry` accepts deferred destruction
commands only for handles that are live at enqueue time. It stores them in FIFO
order and checks each handle again when applying the queue. A handle that became
stale before application produces a stale-target result and cannot affect a
replacement in the same slot.

The caller selects a queue capacity from 1 through 10,000, defaulting to 10,000.
Enqueue fails with an explicit error for a stale or foreign handle or a full
queue. Draining applies at most the configured number of commands and returns
one result per command in order. Cancellation clears all pending commands and
does not change entity state.

The queue invokes no user callbacks. Registry and queue calls must remain
serialized by their owner. Callback-driven or concurrent mutations are outside
this prototype's contract.

## Consequences

This adds deferred destruction at the registry ownership boundary without
introducing a simulation scheduler. Queue processing, snapshot enumeration, and
result storage are explicitly bounded by the configured capacity. ADR 0141 adds
bounded transform, cell membership, activation, and per-cell query storage.
Fixed-step active windows and streaming lifecycle integration remain separate.
