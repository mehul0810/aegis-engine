# Local two-peer scenario (#152, #153, #154)

## Frozen gates

Run `swift test -j 2 --filter LocalPeerTests`. Use one host-owned lobby,
two preapproved local identities, one subscribed UInt32 topic and one
Int32 snapshot per logical tick. At 60 Hz a 17-byte v1 payload costs
at most 1,020 payload bytes per simulated second. The in-memory queue
holds four packets (68 logical bytes). Refuse a fifth without eviction.
Deliver newer snapshots first, drop and delay others, corrupt length,
version and contents, disconnect and reconnect. No rejected frame may
change the replica. The next valid full state must replace prediction.
Expire at exactly three silent ticks in the timeout control. Reject a
duplicate lobby on the same owner, a duplicate join and a forged identity.
After teardown require zero queued frames and no active members.

For a separate regression loop require 10,000 ordered exchanges with
exact values in under two seconds, zero residual queued packets and
at most four queued payloads. This is a local CPU smoke budget. It
includes no network latency, allocation profiling or physical tier claim.
The mock achievement service can acknowledge one identifier per call.
One overlay accepts exactly 10 bytes and one authorized UInt32 key.
Invalid replacements must leave the installed overlay and immutable
package default unchanged. Require offline play after service loss or
removal. External service calls are outside the CPU timing loop.

## Ownership and lifecycle

The game owns a `RuntimeSession<LocalPeerSession>`, a transport and two
trusted `LocalPeerIdentity` objects on one executor. Create distinct
nonzero labels. Give each client only its own identity and member
reference. Retain the same identity object for reconnect. Treat adapters
that hold those references as trusted. Access to another participant's
object grants its local privileges. No process boundary, credentials,
remote authentication or protection from untrusted executable code is
provided. The numeric labels are diagnostic. They never grant entry.

1. Call `start` on the runtime owner to construct the lobby. A second
   start on the same owner fails while active. A different owner may
   host its own lobby. Call `join` once per identity. Two current
   memberships switch the lobby to playing.
2. Before processing each tick call `advance(to:)` with the host's
   monotonic simulation tick. Send explicit heartbeats before expiry.
   No other activity refreshes a heartbeat. At the configured timeout
   of 1…3,600 ticks without one, a membership expires. A backward tick
   is rejected. A paused host clock also pauses timeout.
3. Leave or timeout clears the replica and returns to the lobby.
   Rejoining creates a fresh member even when the label is unchanged.
   A packet from either prior membership cannot update the new pair.
   After reconnect send a fresh full state on the next available tick.
4. Clear the transport on disconnect and call `owner.stop { $0.close() }`
   at teardown. Closing is terminal for the retained session object.
   Start a fresh session before tick exhaustion. The host can keep
   simulating locally without a session or service.

## Local transport and reconciliation

`publish` accepts the authority member and only the lobby's subscribed
nonzero topic. A v1 packet stores the version byte, UInt32 topic, UInt64
tick and signed Int32 value in big-endian order. The immutable local
envelope also retains both membership references and the issued tick.
It cannot be reconstructed from bytes. Pass the envelope and delivered
bytes to `reconcile`. Length, version and equality against the original
payload are checked before applying the value. This comparison detects
in-process transport faults. There is no wire protocol for remote use.

Use `LocalPacketQueue` through `LocalPeerTransport`. Normal delivery
takes index zero. To simulate delay, keep the packet queued. To reorder,
take a later index. To model loss, discard a dequeued packet. Invalid
indices leave the queue unchanged. Overflow rejects the new delivery
and consumes that tick's send allowance. The caller may retain packets
outside the queue and owns those costs. The session keeps one replica
and accepted tick. Newer full snapshots replace speculative `predict`
values even after gaps. Duplicates and older snapshots fail without
mutation. There is no acknowledgement, retry, delta compression,
rollback simulation, clock synchronization or real-time rate limiter.

## Optional adapter and data policy

The caller owns a synchronous `LocalAchievementService` for one local
identity. `unlock` rejects zero identifiers and identity mismatch, returns
false for a missing adapter and propagates adapter failures. The game
decides eligibility, retries and deduplication. Keep external work off
the simulation executor. The test uses a local mock only.

`LocalDataOverlay` stores one immutable default and one optional override.
The host selects a nonzero key and allowed range that includes the
default. The v1 manifest is exactly ten bytes. Version 1 and permission
1 (numeric override only) precede the big-endian UInt32 key and value.
The host supplies the independently authorized key on installation.
Reject unknown permissions, missing authorization, mismatched keys,
unsupported versions, extra bytes and out-of-range values before
replacement. On revocation call `remove()` to restore the default.
The caller bounds input before reading it. The overlay performs no
file access, package mutation, service registration or code execution.

These are engine-authored local regression controls. An independent
pinned game and its own budgets and adapter evidence remain open.
