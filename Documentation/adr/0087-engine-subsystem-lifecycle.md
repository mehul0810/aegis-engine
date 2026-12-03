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

`EngineRuntime` now has a throwing initializer that owns the optional subsystem graph. Its
`.starting` state lets hooks register bounded resources before the session becomes `.running`; a
failed graph start rolls back started subsystems, releases startup-registered resources, and
returns the session to `.created`. Shutdown marks the session stopped, runs subsystem hooks in
reverse dependency order while registered resources are still alive, then releases those
resources. The graph remains synchronous: lifecycle calls should use one executor, and hooks must
not call runtime lifecycle methods recursively. Native-host integration, asynchronous resource
draining, GPU completion waits, configuration loading, and byte-level memory accounting remain
separate work.
