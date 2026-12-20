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
registration order among independent subsystems. Startup failure stops the failing subsystem
first and its started predecessors in reverse order, and reports the underlying error and rollback
order. The runtime returns to its created state so the caller can retry. Successful shutdown is
reverse ordered, idempotent, and terminal.

## Consequences and limits

`EngineRuntime` now has a throwing initializer that owns the optional subsystem graph. Its
`.starting` state lets hooks register bounded resources before the session becomes `.running`; a
failed graph start rolls back started subsystems, releases startup-registered resources, and
returns the session to `.created`. During this disposal interval the runtime stays
`.starting`, detaches all handles and rejects new owners. It drops its references
outside the locks so a destructor can observe the closed gate on another executor.
Nested shutdown reports incomplete and a drain returns `.cancelled` without retiring the
job system. Only the caller can retry once disposal has returned. Other strong references
can still extend a resource's lifetime.

Shutdown runs subsystem hooks in reverse dependency order while registered resources are
still alive, marks the session stopped and releases those resources. The graph remains
synchronous. Lifecycle calls should use one executor, and hooks must
not call runtime lifecycle methods recursively. Native-host integration, asynchronous resource
draining, GPU completion waits, configuration loading, and byte-level memory accounting remain
separate work.

## Bounded startup failure evidence

When a subsystem start throws, `EngineSubsystemStartFailure.receipt` provides an
encodable version 1 record with the failed identifier and the rollback hook order.
`EngineSubsystemRuntime.lastStartFailureReceipt` retains the most recent record
across a successful retry and shutdown. The graph admits at most 64 identifiers of
at most 64 UTF-8 bytes. Calls and reads remain confined to the lifecycle executor.

The record says that synchronous rollback hooks returned. It does not assert that
asynchronous jobs, GPU resources, or external operations retired safely. Subsystem
identifiers are supplied by the caller and must be safe to include in local evidence.
The receipt excludes the underlying error and its potentially sensitive text. The
existing thrown error still exposes that error to the caller, which is responsible
for handling it securely. This record does not capture process termination or a GPU
failure, and it does not establish crash containment or Level 3 qualification.

The opt-in window probe also retains a single versioned [GPU failure
snapshot](../../Sources/Platform/WindowProbeDiagnostics.swift). A failed completion
captures aggregate submission and completion counters on the main actor. It
omits driver messages, paths, labels and game data. A later success does not
erase it. The snapshot does not identify a failed frame or establish that GPU
work recovered. No record is automatically uploaded or persisted.

The generic native snapshot host also retains its latest fixed-schema frame
failure receipt and rate-limits console output. It classifies frame-operation,
render-target allocation, and GPU command completion failures without serializing
the underlying error description or consumer identifiers. The GPU completion
kind follows the terminal frame-admission policy below. These local receipts do
not prove recovery, identify driver faults, or replace consumer-side crash and
symbolication evidence.

The Metal-backed driver regression exercises denied target resize, retains the
old target, checks the one-second receipt output limit and accepts a later valid
resize. It calls the target method directly; it does not demonstrate an MTKView
draw, physical memory pressure or GPU fault recovery.

## Native GPU completion failures

A Metal command buffer that completes with an error puts its native host frame
admission into a terminal state. The shared submission tracker closes admission
and retires the failed ticket under the same lock. Existing submitted commands
keep their accounting and resources until their completion callbacks run.
Reserved but unsubmitted frames are rejected. A duplicate, stale or foreign
completion cannot close a new session. The host reports the terminal failure
without embedding driver error text. Consumers must stop and restart the session
before producing more frames. This does not assert recovery of a failed GPU
command or undo side effects from earlier submissions. Tests inject a completion
failure into the shared tracker and verify drain, stale callbacks and restart;
actual Metal command failure injection remains unverified.
