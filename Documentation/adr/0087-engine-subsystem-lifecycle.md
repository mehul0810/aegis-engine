# ADR 0087: Add bounded synchronous subsystem lifecycle

## Status

Accepted for the experimental Core runtime foundation.

## Context

`EngineRuntime` validates a session clock and owns a bounded set of resource references, while
`RuntimeSession` owns one host resource. Neither defines dependency ordering between engine
subsystems or what happens when a later subsystem fails during startup. The runtime plan names
dependency ordering and partial-start rollback as remaining Core work.

## Decision

Add `EngineSubsystemRuntime` in Core. A game or host supplies up to 64 uniquely named subsystem
descriptors with dependencies and synchronous start/stop hooks. Construction validates all IDs,
dependencies, capacity, and cycles before any hook can run. A stable topological order preserves
registration order among independent subsystems. Startup failure stops only successfully started
subsystems, in reverse order, and reports the failed subsystem, underlying error, and rollback
order. The runtime returns to its created state so the caller can retry. Successful shutdown is
reverse ordered, idempotent, and terminal.

## Consequences and limits

The runtime is synchronous and must be used from one executor. Hooks own their internal thread
rules and must clean up their own partial side effects if their start operation throws before
returning. The contract is not yet wired into `EngineRuntime` or the native host; asynchronous
resource draining, GPU completion waits, configuration loading, and byte-level memory accounting
remain separate work.
