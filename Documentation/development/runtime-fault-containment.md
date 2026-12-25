# Runtime fault containment receipts

[#147](https://github.com/mehul0810/aegis-engine/issues/147) already owns
startup rollback, synchronous lifecycle hooks, job admission, cancellation
and retirement. `EngineRuntime.containFault(_:)` adds a typed first-fault
record to that existing owner, without adding a second executor, renderer,
physics solver or error log. It is an opt-in response to a caller-observed
fatal runtime failure, not a classification of every recoverable error.

Classify only a failure for which the session must stop accepting work,
using `EngineRuntimeFault.Domain` and `Cause`. For example, after the host
has observed a fatal GPU command failure, first gate native frame admission
and call `runtime.containFault(.init(domain: .rendering, cause: .commandFailed))`.
The reason and the normal runtime admission transition are published in one
critical section. The job scheduler then closes its existing admission gate
outside the lifecycle locks. No new job, clock update or registered owner
can pass the runtime gate. The method does not run stop hooks or release
owners and cannot cancel work submitted outside that runtime.

Read `faultReceipt` on the serial host or any reader of the runtime. The
bounded value stores the first reason, the state and registry count at
detection, current state/current registry count and a drain observation.
It contains no raw error, user paths, IDs, stack frames, driver messages,
timestamps or private payloads. There is no automatic export or telemetry.
Its JSON representation is schema version 1. Repeated fault reports retain
the first reason rather than allocating an event history.

Continue the existing shutdown protocol: wait for native GPU retirement,
call `shutdownAndDrain(timeout:)`, and call synchronous `shutdown()` from
the lifecycle executor. The drain receipt distinguishes timeout, cancelled
waiter, waiter-capacity refusal, completed retirement and not yet observed.
Timeout keeps registered owners intact; a late timeout cannot downgrade a
completed retirement. A drained receipt alone does not mean stop hooks have
returned. The stopped state and zero registry count additionally establish
that the runtime's ownership registry was emptied after the hooks returned;
they do not prove physical GPU memory release or third-party destruction.
A terminal session is not restartable. Start a new runtime only after the
consumer has recovered a validated last-good state and resolved the fault.

Requests while created/starting do not turn the existing graph startup
rollback into terminal containment. Inspect its separate
`EngineSubsystemStartupReceipt` for the hooks that rolled back and returned.
A process abort, trapped instruction, unrecoverable driver hang, allocator
failure that terminates a native dependency, or non-returning stop hook
cannot be caught by these APIs. Preserve external crash evidence and isolate
those failure tests from the main process; do not label them recovered.

The added regression source exercises initial containment, first-fault
stability, clock/resource/job refusal, a blocked retirement callback, drain
timeout with retained owners, late publication refusal, retirement,
terminal teardown and a fresh session. The owner waived manual tests and
builds for this draft. Separate native allocator/Metal/I/O injection in
independent pinned consumers, watchdog limits, crash symbolication and
physical lifecycle/resource checks remain open. No default fault policy or
capability maturity is changed.
