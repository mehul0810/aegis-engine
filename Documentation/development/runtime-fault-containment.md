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

## Native command failure and retirement

The native scene and street hosts now use that protocol when an admitted
Metal command reports an error. [ADR 0282](../adr/0282-native-command-containment.md)
covers ordering. GPU failure stops new frames and runtime work. A recoverable
resize refusal, an abandoned frame and a stale callback cannot initiate it.
Already submitted work and admitted checkpoint publication keep their owners.
A new street checkpoint request or snapshot target replacement is refused
after terminal admission closes. A recent transient allocation report cannot
suppress the first terminal command report. A second terminal report from
the same snapshot driver is suppressed.

At the existing backoff interval while waiting, and on completion of a faulted
shutdown, the native host reports a local version 1 shutdown receipt. It gives
the observed stage, wait outcome, pending frames, running and queued jobs,
resource count, GPU failure flag and optional first runtime fault. The street
host polls during nested AppKit event loops and reports `notObserved` for the
wait. The snapshot host distinguishes an expired wait, cancellation and
waiter-capacity refusal. These counters are snapshots taken during retirement.
A timeout alone cannot diagnose a driver hang. Only a completed stop releases
the registry. Neither a timeout nor a new callback overwrites the first fault.

## Child faults and local symbol lookup

The [local verification runner](../../Scripts/verify-macos.py) emits a
`Native phase failure` JSON record when a direct child fails. It identifies the
tested engine commit, phase, one-based command step and outcome. Signal, exit
status, running child timeout, an exhausted phase deadline before launch,
output limit and other phase failures remain separate.
An exit status of 134 does not identify which process received a signal.
The runner still fails and stops that phase. Its ordinary logs can include
paths or output from children. Keep the full logs private.

For an opt-in symbol lookup on this Mac, use the exact trusted thin arm64
executable, its adjacent matching `.dSYM`, the UUID from the selected image
in the local diagnostic and up to 32 hexadecimal image-relative instruction
offsets from **that same image**. Keep crash reports private. Do not pass
absolute process addresses, another library's offsets or stack contents.

```sh
python3 -B Scripts/symbolicate-native-fault.py "$executable" "$image_uuid" "$image_offset"
```

The tool checks each file's Mach-O type, both UUIDs and the executable code
section. Each input file is limited to 512 MiB. Each local tool has a
10-second deadline and a 128 KiB output ceiling. Missing symbols, mismatches, invalid offsets or unresolved
frames fail the entire lookup. The output contains image identity, offsets
and digests of resolved symbols. Add `--show-local-symbols` before the binary
to review names on local stderr. Keep those names private. This does not
collect process reports, attest a crash, resolve inlined frames or upload
diagnostics.

## Checks and limits

Run the [local Mac checks](../../TESTING.md#native-checks-on-a-local-mac).
The isolated Jolt controls exercise admission failure and recovery. The
sector checkpoint test interrupts a child before replacement, restricts a
disposable writer and verifies the good generation in a fresh process.
The Metal retirement test delays real work behind a shared event and then
releases it. Terminal command errors are injected at the ticket boundary.
The release symbol test checks known code and invalid identities without
crashing a process. None of these observations proves recovery from an
actual driver hang or [exhausted solver arena](../adr/0281-physics-contact-storage.md).
Independent application evidence and physical fault qualification remain open.
