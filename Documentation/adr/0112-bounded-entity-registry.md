# ADR 0112: Bound entity identity within one registry

## Status

Proposed for the standalone Core prototype in issue #12.

## Decision

One synchronous simulation owner creates a registry with a capacity from 1 through
10,000 slots. The upper bound matches the first registered-entity fixture in the
project charter. Each registry reserves its slot table and free-index stack once.
A handle identifies the issuing registry, a slot, and its generation. Destruction
invalidates that generation immediately. The most recently freed slot is reused
first. A slot destroyed at the maximum generation retires permanently.

The prototype is internal to Core. A diagnostic snapshot returns live handles in
ascending slot order and can outlive later mutations. Building it scans up to the
registry capacity and allocates space for the current live count. Replay checks
compare slot and generation in operation order. The registry identifier is local
to its lifetime.

## Consequences

The registry owns identity only. No per-frame code enumerates this table. The
next independently testable step is a bounded deferred mutation queue with a
specified application order, overflow behavior and stale-target handling.
Component ownership and active-window scheduling still require separate decisions.
Host teardown and sector lifecycle integration depend on the contracts in #3 and #4.
