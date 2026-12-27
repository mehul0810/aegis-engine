# ADR 0282 — Contain failed native commands before frame retirement

## Problem

For [#147](https://github.com/mehul0810/aegis-engine/issues/147), a valid failed
command closed the [frame tracker](0096-native-host-session-shutdown.md) but the
session could still accept jobs, advance its clock and admit a new checkpoint.
Polling for an empty tracker could then release the session before recording
the failure. Swift task cancellation may call arbitrary user code synchronously,
which cannot run on a Metal command completion thread.

## Decision

Only an accepted failure of a submitted ticket can close the host. Move it
into a pending reporting state while closing the frame gate. Notify the
associated runtime once, outside the tracker lock. Record the first fault
and stop admission before retiring this ticket. Duplicate completions cannot
retire a reporting slot. Admitted peers keep their slots until they complete.
A weak runtime reference avoids an ownership cycle.

Use the same runtime and scheduler locks and job retirement group as normal
shutdown. In the native completion path only, dispatch delivery of the already
claimed cancellations to the system utility queue. Closed queues refuse work
immediately. Cancellation handlers can stall, so both polling and asynchronous
shutdown remain subject to the original retirement guard. The public synchronous
stop method retains its behavior. The host never forcibly releases GPU or job owners.

See [the diagnostic contract](../development/runtime-fault-containment.md)
for redaction, recovery, process failures and release checks. No new process
supervisor, upload service or change to the public fault schema is required.
