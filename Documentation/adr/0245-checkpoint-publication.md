# ADR 0245 — Schedule one checkpoint publication per directory

## Decision

For #146 use the existing job system for off-loop checkpoint writes.
Give one serialized owner a writer and admit one immutable snapshot at
a time. Refuse overlap so that a slow write cannot overtake a newer save.
Games choose whether and when to capture again. A serial queue alone
would still admit stale backlog and compete for memory.

Raw and regional writers can use the runtime's own scheduler through a
package-only publication interface. This keeps the normal lifecycle gate
and retirement callback without exposing the runtime's internal job system.

Keep the existing staging, validation and atomic rename in CheckpointStore.
The job checks cancellation at entry and the store checks again before
rename. Cancellation racing after that check cannot revoke publication.
The package-only publication job therefore preserves the operation's
result. Ordinary jobs still check cancellation again on return.

Bind the store to the opened directory for its lifetime. A queued worker
can outlive the path that was present at admission. Resolving every slot
by URL could then read a different game or replace its staging file.
Use descriptor-relative operations for both generations and staging,
including cancellation cleanup. Check path identity before and after
reading and before staging and publication.

## Consequences

The caller encodes the snapshot and pays for a bounded copy and job
admission. A busy disk can occupy a worker. Use a separate bounded job
system if other work must remain isolated. Dropping the receipt or
cancelling a waiter does not cancel the operation. Keep the owner alive
and observe the final result before reopening the directory.
See the [sector example](../development/sector-checkpoint.md#autosave).
